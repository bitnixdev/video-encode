import Foundation

@main
struct PreviewTests {
    static func main() throws {
        let audio = URL(fileURLWithPath: CommandLine.arguments[1])
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: out) }
        let preview = AudioPreview(destination: out)
        let card = AudioCard(title: "Preview", playbackBar: true)
        preview.start(input: audio, card: card, profile: .standard)
        preview.stop()
        preview.start(input: audio, card: card, profile: .xPost)
        let timeout = Date().addingTimeInterval(30)
        while case .rendering = preview.state, Date() < timeout {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
        if case .failed(let error) = preview.state { fatalError(error) }
        guard case .ready(_, let temp) = preview.state else { fatalError("Preview did not finish") }
        let published = try FileManager.default.contentsOfDirectory(atPath: out.path).filter { $0.hasSuffix(".mp4") }
        precondition(published.isEmpty && temp.lastPathComponent.contains("-x-post-"))
        var edited = card
        edited.title += " revised"
        precondition(preview.matches(audio, card, .xPost))
        precondition(!preview.matches(audio, edited, .xPost))
        precondition(!preview.matches(audio, card, .standard))
        precondition(!preview.matches(nil, card, .xPost))
        let data = try Data(contentsOf: temp)
        let saved = try preview.save()
        preview.stop()
        let savedData = try Data(contentsOf: saved)
        precondition(data == savedData && !FileManager.default.fileExists(atPath: temp.path))
        print("PASS preview render, cancellation, byte-identical save and cleanup")
    }
}
