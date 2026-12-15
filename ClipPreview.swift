import AVKit
import SwiftUI

struct ClipSelection: Equatable {
    let recording: UUID
    let start: Double
    let end: Double
}

struct ClipRecipe: Equatable {
    let selection: ClipSelection
    let profile: EncodeProfile
    let captions: CaptionWindow?
}

/// One temporary source and transcript per marked range. Changing the
/// caption window or export preset never requires another speech request.
final class ClipPreview: ObservableObject {
    @Published private(set) var progress: (String, Double)?
    @Published private(set) var pages = [Captions.Page]()
    @Published private(set) var player: AVPlayer?
    @Published private(set) var saved: URL?
    @Published var error: String?
    @Published var showOutput = false
    @Published var showCaptions = false
    private var job: PreviewJob?
    private var source: Encoder.PreparedClip?
    private var selection: ClipSelection?
    private var rendered: ClipRecipe?
    private var output: URL?

    func matches(_ recipe: ClipRecipe?) -> Bool {
        rendered != nil && rendered == recipe && player != nil
    }

    func hasTranscript(_ range: ClipSelection?) -> Bool {
        selection == range && !pages.isEmpty
    }

    func regroup(_ window: CaptionWindow) {
        guard let source, let cues = source.cues else { return }
        do { pages = try Captions.pages(cues, duration: source.clip.duration, window: window) }
        catch { self.error = error.localizedDescription }
    }

    func start(video: HLSVideo, recipe: ClipRecipe, captionsOnly: Bool, destination: URL,
               encoder: Encoder = Encoder(), read: ((URL) throws -> Data)? = nil) {
        guard progress == nil, recipe.selection.recording == video.id else { return }
        let range = recipe.selection
        do {
            let clip = try video.clip(from: range.start, to: range.end)
            if selection != range {
                stop()
            }
            let job = try self.job ?? PreviewJob(destination: destination, encoder: encoder)
            self.job = job
            selection = range
            error = nil
            clearOutput()
            progress = ("Preparing clip", 0)
            let cached = source
            let file = job.directory.appendingPathComponent("Clip-\(recipe.profile.id)-\(UUID().uuidString.prefix(8)).mp4")
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let report: (String, Double) -> Void = { [weak self] stage, value in
                    DispatchQueue.main.async {
                        guard let self, self.job === job else { return }
                        self.progress = (stage, value)
                    }
                }
                let result = Result {
                    var media = try cached ?? job.encoder.prepareClip(clip, work: job.directory,
                                                                     read: read, progress: report)
                    if recipe.captions != nil {
                        media = try job.encoder.transcribeClip(media, work: job.directory, progress: report)
                    }
                    if !captionsOnly {
                        try job.encoder.renderClip(media, profile: recipe.profile, work: job.directory, output: file,
                                                   captions: recipe.captions, progress: report)
                    }
                    return media
                }
                DispatchQueue.main.async {
                    guard let self, self.job === job else { return }
                    self.progress = nil
                    switch result {
                    case .success(let media):
                        self.source = media
                        if let window = recipe.captions { self.regroup(window) }
                        self.showCaptions = captionsOnly && !self.pages.isEmpty
                        if !captionsOnly {
                            self.rendered = recipe
                            self.output = file
                            self.player = AVPlayer(url: file)
                            self.showOutput = true
                        }
                    case .failure(let error):
                        try? FileManager.default.removeItem(at: file)
                        if self.source?.cues == nil { self.stop() }
                        self.error = error.localizedDescription
                    }
                }
            }
        } catch { self.error = error.localizedDescription }
    }

    func save(_ recipe: ClipRecipe, destination: URL) throws -> URL {
        guard matches(recipe), let output, progress == nil else {
            throw EncodeError.message("Render the current clip before saving.")
        }
        if let saved { return saved }
        let url = destination.appendingPathComponent(output.lastPathComponent)
        try FileManager.default.linkItem(at: output, to: url)
        saved = url
        return url
    }

    private func clearOutput() {
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let output { try? FileManager.default.removeItem(at: output) }
        output = nil
        saved = nil
        rendered = nil
        showOutput = false
    }

    func stop() {
        job?.encoder.cancel()
        job = nil
        source = nil
        selection = nil
        pages = []
        showCaptions = false
        progress = nil
        error = nil
        clearOutput()
    }
}
