import AppKit
import Combine

final class EncodeModel: ObservableObject {
    @Published var profiles: [EncodeProfile] = []
    @Published var profileWarning: String?
    private var profileStore: ProfileStore?

    init() {
        do { profileStore = try ProfileStore() }
        catch { profileWarning = error.localizedDescription }
        reloadProfiles()
    }

    func reloadProfiles() {
        guard let profileStore else { return }
        profileStore.reload()
        profiles = profileStore.profiles
        profileWarning = profileStore.warning
    }

    func showProfileConfiguration() {
        let url = ProfileStore.configurationURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            profileWarning = "Using bundled defaults. To override them, add ~/Library/Application Support/Video Encode/profiles.json."
        }
    }

    @Published var busy = false
    @Published var fileName = ""
    @Published var phase = ""
    @Published var fraction = 0.0
    @Published var outputs: [URL] = []
    @Published var error: String?
    @Published var cancelling = false
    private var encoder: Encoder?
    var didFinish: (() -> Void)?
    let destination = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Screenshots", isDirectory: true)

    var editClip: (() -> Void)?
    var editAudio: ((URL?) -> Void)?

    func prepareAudio(_ urls: [URL]) {
        guard !busy else { return }
        guard urls.count == 1, let url = urls.first, url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            error = "Choose one audio file per video."
            return
        }
        error = nil
        editAudio?(url)
    }

    func exportAudio(_ url: URL, card: AudioCard, profile: AudioExportProfile) {
        enqueue([url], title: "audio video") { worker, input, destination, progress in
            try worker.encodeAudio(input, card: card, profile: profile, destination: destination, progress: progress)
        }
    }

    func start(_ urls: [URL], profile: EncodeProfile) {
        guard !cancelling, !urls.isEmpty else { return }
        reloadProfiles()
        guard let profile = profiles.first(where: { $0.id == profile.id }) else {
            error = "That profile was removed. Choose one from the updated list."
            return
        }
        guard urls.allSatisfy({ $0.isFileURL && (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }) else {
            error = "Choose video files, not folders or remote links."
            return
        }
        enqueue(urls, title: profile.title) { worker, input, destination, progress in
            try worker.encode(input, profile: profile, destination: destination, progress: progress)
        }
    }

    typealias Operation = (Encoder, URL, URL, @escaping (String, Double) -> Void) throws -> URL
    struct Job: Identifiable {
        let id = UUID()
        let input: URL
        let title: String
        let encode: Operation
    }

    @Published private(set) var pending: [Job] = []
    @Published private(set) var failures: [String] = []

    func enqueue(_ urls: [URL], title: String, encode: @escaping Operation) {
        guard !cancelling, !urls.isEmpty else { return }
        error = nil
        pending += urls.map { Job(input: $0, title: title, encode: encode) }
        guard !busy else { return }
        outputs = []
        failures = []
        busy = true
        runNext()
    }

    private func runNext() {
        guard !pending.isEmpty else {
            encoder = nil
            busy = false
            cancelling = false
            didFinish?()
            return
        }

        let job = pending.removeFirst()
        let worker = Encoder()
        encoder = worker
        fileName = "\(job.title) · \(job.input.lastPathComponent)"
        phase = "Preparing"
        fraction = 0
        DispatchQueue.global(qos: .userInitiated).async { [destination] in
            let result = Result {
                try job.encode(worker, job.input, destination) { phase, value in
                    DispatchQueue.main.async {
                        guard self.encoder === worker else { return }
                        self.phase = phase
                        self.fraction = value
                    }
                }
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let url): self.outputs.append(url)
                case .failure(EncodeError.cancelled): break
                case .failure(let error):
                    self.failures.append("\(self.fileName): \(error.localizedDescription)")
                }
                self.runNext()
            }
        }
    }

    func choose(_ profile: EncodeProfile) {
        guard !cancelling else { return }
        let panel = NSOpenPanel()
        panel.title = "Encode to \(profile.title)"
        panel.prompt = busy ? "Queue" : "Encode"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        // Do not restrict UTTypes: Matroska/WebM may not be registered with Finder.
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { start(panel.urls, profile: profile) }
    }

    func cancel() {
        guard busy else { return }
        cancelling = true
        pending.removeAll()
        encoder?.cancel()
    }

    func savedPreview(_ url: URL) {
        outputs = [url]
        error = nil
        failures = []
    }
    func reveal() { NSWorkspace.shared.activateFileViewerSelecting(outputs) }
}
