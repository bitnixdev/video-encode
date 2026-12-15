import AVKit
import SwiftUI

/// Keep the render on the destination volume so Save can publish the reviewed
/// bytes atomically. A cancelled worker retains its directory until it exits.
final class PreviewJob {
    let encoder: Encoder
    let directory: URL

    init(destination: URL, encoder: Encoder = Encoder()) throws {
        self.encoder = encoder
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        directory = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask,
                               appropriateFor: destination, create: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

final class AudioPreview: ObservableObject {
    enum State {
        case editing
        case rendering(String, Double)
        case ready(AVPlayer, URL)
        case failed(String)
    }
    @Published private(set) var state = State.editing
    private var job: PreviewJob?
    private var source: (URL, AudioCard, AudioExportProfile)?
    let destination: URL

    init(destination: URL) { self.destination = destination }

    func matches(_ input: URL?, _ card: AudioCard, _ profile: AudioExportProfile) -> Bool {
        guard let source else { return false }
        return source.0 == input && source.1 == card && source.2 == profile
    }

    var isRendering: Bool { if case .rendering = state { return true }; return false }

    func start(input: URL, card: AudioCard, profile: AudioExportProfile) {
        stop()
        do {
            let job = try PreviewJob(destination: destination)
            self.job = job
            source = (input, card, profile)
            state = .rendering("Preparing preview", 0)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let result = Result {
                    try job.encoder.encodeAudio(input, card: card, profile: profile, destination: job.directory) { stage, value in
                        RunLoop.main.perform(inModes: [.modalPanel, .default]) { [weak self] in
                            guard let self, self.job === job else { return }
                            self.state = .rendering(stage, value)
                        }
                    }
                }
                RunLoop.main.perform(inModes: [.modalPanel, .default]) { [weak self] in
                    guard let self, self.job === job else { return }
                    switch result {
                    case .success(let url): self.state = .ready(AVPlayer(url: url), url)
                    case .failure(let error): self.job = nil; self.state = .failed(error.localizedDescription)
                    }
                }
            }
        } catch { state = .failed(error.localizedDescription) }
    }

    func save() throws -> URL {
        guard case .ready(_, let url) = state else { throw EncodeError.message("Wait for the preview to finish.") }
        let output = destination.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.linkItem(at: url, to: output)
        return output
    }

    func stop() {
        if case .ready(let player, _) = state { player.pause(); player.replaceCurrentItem(with: nil) }
        job?.encoder.cancel()
        job = nil
        source = nil
        state = .editing
    }
}

struct PreviewPlayer: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
}

struct PreviewView: View {
    @ObservedObject var preview: AudioPreview
    let matchesEditor: Bool
    let canRender: Bool
    let render: () -> Void

    private var renderLabel: String {
        if case .ready = preview.state { return "Update Preview" }
        return "Render Preview"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Video preview").font(.headline)
            ZStack {
                Color.black
                switch preview.state {
                case .ready(let player, _): PreviewPlayer(player: player)
                case .rendering(let stage, let fraction):
                    VStack(spacing: 10) { ProgressView(value: fraction); Text(stage) }
                        .frame(width: 190).foregroundStyle(.white)
                default:
                    Image(systemName: "film").font(.largeTitle).foregroundStyle(.gray).accessibilityHidden(true)
                }
            }.aspectRatio(16.0/9.0, contentMode: .fit).clipped()
            if case .failed(let message) = preview.state {
                Text(message).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if case .ready = preview.state, !matchesEditor {
                Label("Settings changed. Update the preview to see your edits.", systemImage: "arrow.clockwise")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if preview.isRendering {
                Button("Stop Preview") { preview.stop() }
            } else {
                Button(renderLabel) { render() }
                    .keyboardShortcut("p", modifiers: .command).disabled(!canRender).help("Render preview (⌘P)")
            }
        }
    }
}
