import Foundation
import Speech

// The encoder runs on a worker queue. Apple's callbacks may arrive on the main
// queue, which must remain free for the permission prompt and cancellation.
private final class Reply<Value> {
    private let ready = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var result: Result<Value, Error>?

    func finish(_ value: Result<Value, Error>) {
        lock.lock(); defer { lock.unlock() }
        guard result == nil else { return }
        result = value
        ready.signal()
    }

    func wait(check: () throws -> Void) throws -> Value {
        let deadline = DispatchTime.now() + 120
        while ready.wait(timeout: .now() + .milliseconds(100)) == .timedOut {
            try check()
            if DispatchTime.now() >= deadline {
                throw EncodeError.message("Speech recognition timed out. Try again or turn off spoken captions.")
            }
        }
        try check()
        lock.lock(); defer { lock.unlock() }
        return try result!.get()
    }
}

enum LocalSpeech {
    static func recognize(_ audio: URL, check: () throws -> Void) throws -> [SpeechCue] {
        var status = SFSpeechRecognizer.authorizationStatus()
        if status == .notDetermined {
            let reply = Reply<SFSpeechRecognizerAuthorizationStatus>()
            RunLoop.main.perform(inModes: [.default, .modalPanel]) {
                SFSpeechRecognizer.requestAuthorization { reply.finish(.success($0)) }
            }
            status = try reply.wait(check: check)
        }
        guard status == .authorized else {
            throw EncodeError.message("Allow Video Encode in System Settings → Privacy & Security → Speech Recognition, or turn off spoken captions.")
        }
        guard let recognizer = SFSpeechRecognizer(), recognizer.supportsOnDeviceRecognition, recognizer.isAvailable else {
            throw EncodeError.message("On-device speech recognition is unavailable for this Mac’s language. Check your Dictation language or turn off spoken captions.")
        }
        // The editor can be in AppKit's modal loop while rendering a preview.
        recognizer.queue = OperationQueue()
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        let reply = Reply<[SpeechCue]>()
        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                reply.finish(.success(result.bestTranscription.segments.map {
                    SpeechCue(start: $0.timestamp, end: $0.timestamp + $0.duration, text: $0.substring)
                }))
            } else if let error = error as NSError? {
                // Speech reports silence this way, including instrumental breaks.
                if error.domain == "kAFAssistantErrorDomain", error.code == 1110 { reply.finish(.success([])) }
                else { reply.finish(.failure(EncodeError.message("On-device transcription failed: \(error.localizedDescription)"))) }
            }
        }
        defer { task.cancel() }
        return try withExtendedLifetime(recognizer) { try reply.wait(check: check) }
    }
}
