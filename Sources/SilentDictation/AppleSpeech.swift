import Foundation
@preconcurrency import Speech

/// Built-in macOS speech recognition, used for spoken-take transcripts when the optional
/// Whistle runtime from the original project is not installed. Runs on-device when supported.
enum AppleSpeech {
    static func authorize() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
    }

    static var recognizer: SFSpeechRecognizer? {
        SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    }

    static func transcribe(_ audio: URL) async throws -> String {
        guard let recognizer, recognizer.isAvailable else {
            throw PrototypeError.message("Apple speech recognition is not available right now.")
        }
        let request = SFSpeechURLRecognitionRequest(url: audio)
        request.shouldReportPartialResults = false
        if recognizer.supportsOnDeviceRecognition { request.requiresOnDeviceRecognition = true }
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
        }
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    if once.claim() { continuation.resume(returning: result.bestTranscription.formattedString) }
                } else if let error {
                    guard once.claim() else { return }
                    // 1110 is "no speech detected": an empty transcript, not a failure.
                    if (error as NSError).code == 1110 { continuation.resume(returning: "") }
                    else { continuation.resume(throwing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) {
                guard once.claim() else { return }
                task.cancel()
                continuation.resume(throwing: PrototypeError.message("Transcription timed out."))
            }
        }
    }
}
