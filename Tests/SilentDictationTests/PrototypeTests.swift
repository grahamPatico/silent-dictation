import Foundation
import XCTest
@testable import SilentDictation

final class PrototypeTests: XCTestCase {
    func testTimeWarpMatchesDifferentTempoAndRejectsControls() throws {
        let first = UUID()
        let second = UUID()
        let reference = try XCTUnwrap(Trace(motion(0, duration: 1.3)))
        let newTempo = try XCTUnwrap(Trace(motion(0, duration: 2.1, warp: 1.35)))
        let other = try XCTUnwrap(Trace(motion(1, duration: 1.45)))
        let idle = try XCTUnwrap(Trace(motion(nil, duration: 1.5)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .spoken, trace: reference),
            Example(label: second, pairIndex: 1, kind: .spoken, trace: other),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle)
        ])
        XCTAssertLessThan(reference.distance(to: newTempo), reference.distance(to: other))
        XCTAssertEqual(classifier.match(newTempo)?.label, first)
        XCTAssertNil(classifier.match(idle))
    }

    func testClosePhrasesReturnTentativeGuessWhileControlsAreRejected() throws {
        let first = UUID()
        let second = UUID()
        let phrase = try XCTUnwrap(Trace(motion(0, duration: 1.5)))
        let idle = try XCTUnwrap(Trace(motion(nil, duration: 1.5)))
        let head = try XCTUnwrap(Trace(motion(0, duration: 1.5, amplitude: 0.7)))
        let classifier = MotionClassifier([
            Example(label: first, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: second, pairIndex: 1, kind: .silent, trace: phrase),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: idle, control: .idle),
            Example(label: nil, pairIndex: nil, kind: .trainingControl, trace: head, control: .head)
        ])
        let match = try XCTUnwrap(classifier.match(phrase))
        XCTAssertTrue(match.tentative)
        XCTAssertEqual(Set([match.label, try XCTUnwrap(match.alternative)]), Set([first, second]))
        XCTAssertNil(classifier.match(idle))
        XCTAssertNil(classifier.match(head))

        let encoded = try JSONEncoder().encode(classifier)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacy.removeValue(forKey: "calibration")
        let restored = try JSONDecoder().decode(MotionClassifier.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertNil(restored.match(phrase))
    }

    func testTrainAndReloadKeepBothModelsAndExcludeHeldOutAndReplacedTakes() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = DatasetStore(folder: folder)
        var dataset = try store.load()
        dataset.recordSpoken = true // The original paired spoken + silent flow.
        let testPhrase = dataset.phrases[0]
        let outdated = take(kind: .spoken, phrase: testPhrase, pairIndex: 1)
        dataset.takes.append(outdated)
        for (channel, phrase) in dataset.phrases.prefix(2).enumerated() {
            for kind in [TakeKind.spoken, .silent] {
                let example = take(kind: kind, phrase: phrase, pairIndex: 1)
                if channel == 0 && kind == .spoken {
                    dataset.takes[0].supersededBy = example.id
                }
                try store.writeMotion(motion(channel, duration: kind == .spoken ? 1.3 : 1.8), id: example.id)
                dataset.takes.append(example)
            }
        }
        dataset.takes.append(take(kind: .evaluation, phrase: testPhrase))
        dataset.takes.append(take(kind: .practice))
        dataset.takes.append(take(kind: .spoken, phrase: testPhrase, pairIndex: 2))
        let control = take(kind: .trainingControl, controlIndex: 0)
        try store.writeMotion(motion(nil, duration: 1.5), id: control.id)
        dataset.takes.append(control)
        try store.save(dataset)
        let loaded = try store.load()
        // Collection goes round by round, so the untouched third phrase's first round comes next.
        XCTAssertEqual(loaded.nextPair, PairSlot(phraseID: loaded.phrases[2].id, index: 1))
        let fitted = try ModelBundle.train(dataset: loaded, store: store)
        XCTAssertFalse(fitted.trainingIDs.contains(outdated.id))
        XCTAssertEqual(fitted.spoken.examples.map(\.kind), [.spoken, .spoken, .trainingControl])
        XCTAssertEqual(fitted.combined.examples.map(\.kind), [.spoken, .silent, .spoken, .silent, .trainingControl])
        try store.writeModel(fitted)
        let restored = try store.readModel(fitted.id)
        let fresh = Trace(motion(0, duration: 1.7, warp: 1.25))
        XCTAssertEqual(restored.predict(fresh, combined: false).phraseID, testPhrase.id)
        XCTAssertEqual(restored.predict(fresh, combined: true).phraseID, testPhrase.id)
    }

    private func motion(_ channel: Int?, duration: Double, warp: Double = 1, amplitude: Double = 0.07) -> [MotionSample] {
        let steps = Int(duration * 50)
        return (0...steps).map { index in
            let progress = pow(Double(index) / Double(steps), warp)
            let value = amplitude * sin(progress * 4 * .pi) * sin(progress * .pi)
            return MotionSample(timestamp: 100 + Double(index) / 50,
                                rotationX: channel == 0 ? value : 0, rotationY: channel == 1 ? value : 0,
                                rotationZ: 0, accelerationX: 0, accelerationY: 0, accelerationZ: 0)
        }
    }

    private func take(kind: TakeKind, phrase: Phrase? = nil, pairIndex: Int? = nil,
                      controlIndex: Int? = nil) -> Take {
        Take(id: UUID(), kind: kind, phraseID: phrase?.id, label: phrase?.text, pairIndex: pairIndex,
             control: controlIndex.map { Dataset.trainingControls[$0] }, controlIndex: controlIndex,
             evaluationID: nil, evaluationIndex: nil, recordedAt: Date(), startedAtUptime: 100,
             stoppedAtUptime: 102, audioStartedAtUptime: nil, sampleCount: 101, observedHz: 50)
    }
}
