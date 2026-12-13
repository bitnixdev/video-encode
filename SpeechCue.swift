import Foundation

struct SpeechCue: Codable {
    let start: Double
    let end: Double
    let text: String
}

// Shared by the app (macOS 13+) and the separately built macOS 26 helper.
enum FileSpeechResult: Codable {
    case unavailable
    case transcription([SpeechCue])
}
