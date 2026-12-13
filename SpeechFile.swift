import AVFoundation
import Foundation
import Speech

// Built separately with the macOS 26+ SDK. The app only launches this helper
// on supported systems. Do not install language assets or use a network API.
@main
struct SpeechFile {
    static func main() async {
        guard CommandLine.arguments.count == 2 else {
            FileHandle.standardError.write(Data("Usage: transcribe-file AUDIO\n".utf8)); exit(2)
        }
        do {
            let result = try await transcribe(URL(fileURLWithPath: CommandLine.arguments[1]))
            FileHandle.standardOutput.write(try JSONEncoder().encode(result))
        } catch {
            FileHandle.standardError.write(Data("On-device file transcription failed: \(error.localizedDescription)\n".utf8)); exit(1)
        }
    }

    static func transcribe(_ url: URL) async throws -> FileSpeechResult {
        guard SpeechTranscriber.isAvailable,
              let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current),
              await SpeechTranscriber.installedLocales.contains(locale) else { return .unavailable }
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [], attributeOptions: [.audioTimeRange])
        let analyzer = SpeechAnalyzer(modules: [module])
        let file = try AVAudioFile(forReading: url)
        // No volatile results requested: each delivered range is final. Keep
        // *all* ranges, not just the recognizer's last utterance after a pause.
        async let cues: [SpeechCue] = collect(module)
        do {
            try await analyzer.start(inputAudioFile: file, finishAfterFile: true)
            return try await .transcription(cues)
        } catch {
            await analyzer.cancelAndFinishNow()
            throw error
        }
    }

    private static func collect(_ module: SpeechTranscriber) async throws -> [SpeechCue] {
        var cues: [SpeechCue] = []
        for try await result in module.results {
            var phrase: [SpeechCue] = []
            var hasUntimedWord = false
            for run in result.text.runs {
                let text = String(result.text[run.range].characters).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if let time = run.audioTimeRange, time.duration.seconds > 0 {
                    phrase.append(SpeechCue(start: time.start.seconds, end: time.end.seconds, text: text))
                } else { hasUntimedWord = true; break }
            }
            if hasUntimedWord {
                cues.append(SpeechCue(start: result.range.start.seconds, end: result.range.end.seconds,
                                      text: String(result.text.characters)))
            } else { cues.append(contentsOf: phrase) }
        }
        return cues
    }
}
