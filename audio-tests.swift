import Foundation

@main
struct AudioTests {
    static func main() throws {
        let args = CommandLine.arguments.dropFirst().map { URL(fileURLWithPath: $0) }
        let (input, banner, photo, out, silent) = (args[0], args[1], args[2], args[3], args[4])
        let words = ["one", "two", "three", "four", "five", "six", #"seven?")"#]
        let cues = words.enumerated().map { index, text in
            let start = 0.2 + Double(index) * 0.32 + (index >= 4 ? 0.62 : 0)
            return SpeechCue(start: start, end: start + 0.30, text: text)
        }
        let script = try Captions.script(cues, duration: 3, y: 370, window: .threeSeconds)
        let lines = script.components(separatedBy: "\n").filter { $0.hasPrefix("Dialogue:") }
        precondition(lines.count == 2 && lines[0].contains("four") && !lines[0].contains("five"))
        precondition(lines[0].contains(#"\move(640,370,640,362"#) && lines[0].contains(#"\fad("#))
        precondition(lines[1].contains(#"seven{\1c&HAAAAAA&}?")"#), "Trailing punctuation must stay gray")
        func pageCount(_ cues: [SpeechCue], _ window: CaptionWindow) throws -> Int {
            try Captions.script(cues, duration: 4, y: 392, window: window)
                .split(separator: "\n").filter { $0.hasPrefix("Dialogue:") }.count
        }
        // Identical continuous speech, no gaps: only the window changes.
        let continuous = (0..<12).map { SpeechCue(start: Double($0)/4, end: Double($0+1)/4, text: "word\($0)") }
        for (window, expected): (CaptionWindow, Int) in [(.ms25, 12), (.ms250, 12), (.halfSecond, 6), (.oneSecond, 3), (.threeSeconds, 1)] {
            let count = try pageCount(continuous, window)
            precondition(count == expected)
        }
        let slowPhrase = try Captions.script([SpeechCue(start: 0, end: 2, text: "long phrase")], duration: 2, y: 392, window: .ms25)
        precondition(slowPhrase.contains("Dialogue: 0,0:00:00.00,0:00:02.00"))
        let encoder = Encoder(fileSpeechTool: nil) { file, check in
            try check()
            precondition(file.pathExtension == "wav" && FileManager.default.fileExists(atPath: file.path))
            return cues
        }
        let card = AudioCard(title: "Night shift: side A", subtitle: "Volume 01 · 100% local", artwork: photo, background: banner)
        func export(_ input: URL, _ card: AudioCard, _ profile: AudioExportProfile = .standard) throws -> URL {
            try encoder.encodeAudio(input, card: card, profile: profile, destination: out) { _, fraction in
                precondition((0...1).contains(fraction))
            }
        }
        let bannerVideo = try export(input, card, .xPost)
        precondition(bannerVideo.lastPathComponent.contains("-x-post-"))
        var captionCard = card
        captionCard.spokenCaptions = true
        captionCard.captionWindow = .threeSeconds
        let captionVideo = try export(input, captionCard, .xPost)
        if #available(macOS 26, *) {
            // The build must not request permission or depend on installed language models.
            let fixture = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fixture) }
            let tool = fixture.appendingPathComponent("transcribe")
            try "#!/bin/sh\ntest -s \"$1\" && test \"${1##*.}\" = caf && exec /bin/cat \"$0.json\"\n"
                .write(to: tool, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
            let payload = tool.appendingPathExtension("json")
            var fallbackCalls = 0
            let modern = Encoder(fileSpeechTool: tool) { _, _ in fallbackCalls += 1; return cues }
            for response in [FileSpeechResult.transcription(cues), .unavailable] {
                try JSONEncoder().encode(response).write(to: payload)
                _ = try modern.encodeAudio(input, card: captionCard, destination: fixture) { _, _ in }
                if case .transcription = response { precondition(fallbackCalls == 0) }
            }
            precondition(fallbackCalls == 1)
        }
        let plainVideo = try export(input, AudioCard(title: "", playbackBar: false))
        let coverVideo = try export(input, AudioCard(title: "Mix: '100%' [夜];", artwork: photo))
        for (source, options) in [(silent, card), (input, AudioCard(title: "", artwork: silent))] {
            do {
                _ = try export(source, options)
                fatalError("Unreadable artwork or missing audio track unexpectedly succeeded")
            } catch EncodeError.message {}
        }
        do {
            _ = try export(args[5], card, .xPost)
            fatalError("X accepted a clip shorter than half a second")
        } catch EncodeError.message(let message) { precondition(message.contains("half a second")) }
        // Apple may report contiguous words despite a gap that ends a few ms
        // before their common boundary. A quiet dip deep inside a word is not a split.
        let touching = [SpeechCue(start: 0, end: 0.5, text: "one"), SpeechCue(start: 0.5, end: 1, text: "two"),
                        SpeechCue(start: 1, end: 1.25, text: "one"), SpeechCue(start: 1.25, end: 1.5, text: "two")]
        let refined = WordBoundaries.refine(touching, quietIntervals: [0.21..<0.3, 0.64..<0.98])
        precondition(refined[0].end == 0.5 && refined[1].start == 0.5)
        precondition(refined[1].end == 0.64 && refined[2].start == 0.98)
        let noisy = WordBoundaries.refine(refined, quietIntervals: [])
        precondition(noisy[2].start == refined[2].start && noisy[1].end == refined[1].end)
        let edgeEncoder = Encoder(fileSpeechTool: nil) { _, _ in touching }
        var edgeCard = AudioCard(title: "", playbackBar: false, spokenCaptions: true)
        func edgeExport(_ window: CaptionWindow) throws -> URL {
            edgeCard.captionWindow = window
            return try edgeEncoder.encodeAudio(args[6], card: edgeCard, destination: out) { _, _ in }
        }
        let separated = try edgeExport(.ms250), together = try edgeExport(.threeSeconds)
        let phrase = "This longer caption wraps across the screen without hiding the word currently being spoken"
            .split(separator: " ")
        let wrappedEncoder = Encoder(fileSpeechTool: nil) { _, _ in
            phrase.enumerated().map { i, word in
                SpeechCue(start: Double(i)/5, end: Double(i+1)/5, text: String(word))
            }
        }
        let wrapped = try wrappedEncoder.encodeAudio(input, card: edgeCard, destination: out) { _, _ in }
        let names = try FileManager.default.contentsOfDirectory(atPath: out.path)
        precondition(names.count == 7, "Only complete MP4s should survive")
        print(bannerVideo.path)
        print(plainVideo.path)
        print(coverVideo.path)
        print(captionVideo.path)
        print(separated.path)
        print(together.path)
        print(wrapped.path)
    }
}
