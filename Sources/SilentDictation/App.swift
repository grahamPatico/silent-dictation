import AppKit
import SwiftUI

@main
enum Entry {
    @MainActor
    static func main() {
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            runSelfTest()
        } else if arguments.contains("--probe-motion") {
            runMotionProbe()
        } else if let index = arguments.firstIndex(of: "--transcribe"),
                  arguments.indices.contains(index + 1) {
            do {
                let runtime = try WhistleRuntime.installed()
                print(try runtime.transcribe(URL(fileURLWithPath: arguments[index + 1])))
            } catch {
                fputs("\(error.localizedDescription)\n", stderr)
                exit(1)
            }
        } else {
            SilentDictationApp.main()
        }
    }
}

@MainActor
private struct SilentDictationApp: App {
    @StateObject private var session = Session()

    var body: some Scene {
        Window("Silent Dictation", id: "workspace") {
            WorkspaceView(session: session)
        }
        .defaultSize(width: 1060, height: 620)
    }
}

/// Leave-one-out accuracy of the lip model on the saved training takes, with and without trimming.
private func runSelfTest() {
    let store = DatasetStore()
    guard let dataset = try? store.load() else { print("No dataset."); return }
    for trim in [false, true] {
        var examples: [Example] = []
        for take in dataset.trainingTakes where take.kind == .silent || take.kind == .spoken {
            guard let samples = try? store.readLips(take.id), let trace = Trace(lips: samples, trim: trim) else { continue }
            examples.append(Example(label: take.phraseID, pairIndex: take.pairIndex, kind: take.kind, trace: trace))
        }
        let accuracy = FusionModel.leaveOneOutAccuracy(examples)
        print(String(format: "lips trim=%@ takes=%d leave-one-out=%.0f%%", "\(trim)", examples.count, accuracy * 100))
    }
}
