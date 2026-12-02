import AVFoundation
import Foundation

struct WhistleRuntime {
    let python: URL
    let weights: URL
    let script: URL

    static func installed() throws -> Self {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let state = home.appendingPathComponent("dev/memo-agent/state", isDirectory: true)
        let env = ProcessInfo.processInfo.environment
        let python = env["SILENT_DICTATION_WHISTLE_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("cactus-runtime/bin/python")
        let weights = env["SILENT_DICTATION_WHISTLE_WEIGHTS"].map { URL(fileURLWithPath: $0) }
            ?? state.appendingPathComponent("models/whistle/whistle.cact")
        guard FileManager.default.isExecutableFile(atPath: python.path),
              FileManager.default.isReadableFile(atPath: weights.path),
              let script = Bundle.main.url(forResource: "whistle", withExtension: "py") else {
            throw PrototypeError.message("Transcripts off (optional Whistle runtime not installed). Recording works.")
        }
        return Self(python: python, weights: weights, script: script)
    }

    func check() throws {
        let reply = try run(audio: nil)
        guard reply.ready == true else { throw PrototypeError.message("Whistle did not report ready.") }
    }

    func transcribe(_ audio: URL) throws -> String {
        let reply = try run(audio: audio)
        guard let text = reply.text else { throw PrototypeError.message("Whistle returned no transcript field.") }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Reply: Decodable {
        var ready: Bool?
        var text: String?
    }

    private func run(audio: URL?) throws -> Reply {
        let process = Process()
        process.executableURL = python
        process.arguments = [script.path, weights.path] + (audio.map { [$0.path] } ?? [])
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 25, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        if process.terminationStatus == 0,
           let reply = lines.reversed().lazy.compactMap({ try? JSONDecoder().decode(Reply.self, from: Data($0.utf8)) }).first {
            return reply
        }
        let detail = lines.last.map(String.init) ?? "Process exited with status \(process.terminationStatus)."
        throw PrototypeError.message("Whistle failed. \(detail)")
    }
}

func startMicrophone(at url: URL) throws -> AVAudioRecorder {
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16,
        AVLinearPCMIsBigEndianKey: false,
        AVLinearPCMIsFloatKey: false
    ]
    let recorder = try AVAudioRecorder(url: url, settings: settings)
    guard recorder.prepareToRecord(), recorder.record() else {
        throw PrototypeError.message("The microphone could not start. Check the default input in Sound settings.")
    }
    return recorder
}

func ensureAudioRecorded(at url: URL) throws {
    let file = try AVAudioFile(forReading: url)
    guard file.length >= 1600, file.fileFormat.sampleRate == 16_000, file.fileFormat.channelCount == 1 else {
        throw PrototypeError.message("The microphone did not save usable 16 kHz audio. Try the spoken take again.")
    }
}
