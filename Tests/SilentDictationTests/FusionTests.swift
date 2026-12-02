import Foundation
import XCTest
@testable import SilentDictation

final class FusionTests: XCTestCase {
    func testLegacyTraceDecodesAsMotionAndMismatchedChannelsNeverMatch() throws {
        let motion = try XCTUnwrap(Trace(motion(0, duration: 1.4)))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(motion)) as? [String: Any])
        json.removeValue(forKey: "channels")
        json.removeValue(forKey: "emphasis")
        let legacy = try JSONDecoder().decode(Trace.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(legacy.channels, 6)
        XCTAssertEqual(legacy.distance(to: motion), 0, accuracy: 1e-9)

        let lipsOnly = try XCTUnwrap(Trace(times: (0..<30).map { Double($0) / 30 },
                                           rows: (0..<30).map { [sin(Double($0) / 4), 0, 0] },
                                           scale: [0.05, 0.05, 0.05], emphasis: [1, 1, 1], maxGap: 0.4))
        XCTAssertEqual(lipsOnly.distance(to: motion), .infinity)
    }

    func testCameraSeparatesPhrasesThatMotionCannot() throws {
        let first = UUID()
        let second = UUID()
        // Both phrases move the AirPods identically; only the mouth shape differs.
        var examples: [Example] = []
        for pair in 1...3 {
            for (label, channel) in [(first, 0), (second, 1)] {
                examples.append(Example(label: label, pairIndex: pair, kind: .silent,
                                        trace: try XCTUnwrap(Trace(motion(0, duration: 1.4 + 0.1 * Double(pair)))),
                                        lips: try XCTUnwrap(Trace(lips: lips(channel, duration: 1.4)))))
            }
        }
        examples.append(Example(label: nil, pairIndex: nil, kind: .trainingControl,
                                trace: try XCTUnwrap(Trace(motion(nil, duration: 1.5))), control: .idle,
                                lips: try XCTUnwrap(Trace(lips: lips(nil, duration: 1.5)))))
        let fusion = FusionModel(examples)
        XCTAssertNotNil(fusion.lips)
        XCTAssertGreaterThan(try XCTUnwrap(fusion.lipAccuracy), try XCTUnwrap(fusion.motionAccuracy))

        let query = try XCTUnwrap(Trace(motion(0, duration: 1.6)))
        let match = try XCTUnwrap(fusion.match(motion: query, lips: Trace(lips: lips(1, duration: 1.7))))
        XCTAssertEqual(match.label, second)
        XCTAssertEqual(match.lipLabel, second)
        XCTAssertNil(fusion.match(motion: try XCTUnwrap(Trace(motion(nil, duration: 1.5))),
                                  lips: Trace(lips: lips(nil, duration: 1.5))))
    }

    func testCameraOnlyModelRecognizesWithoutAirPods() throws {
        let first = UUID()
        let second = UUID()
        var lipExamples: [Example] = []
        for pair in 1...3 {
            for (label, channel) in [(first, 0), (second, 1)] {
                lipExamples.append(Example(label: label, pairIndex: pair, kind: .silent,
                                           trace: try XCTUnwrap(Trace(lips: lips(channel, duration: 1.3 + 0.1 * Double(pair))))))
            }
        }
        lipExamples.append(Example(label: nil, pairIndex: nil, kind: .trainingControl,
                                   trace: try XCTUnwrap(Trace(lips: lips(nil, duration: 1.5))), control: .idle))
        let fusion = FusionModel(motion: [], lips: lipExamples)
        XCTAssertNil(fusion.motion)
        XCTAssertEqual(try XCTUnwrap(fusion.match(motion: nil, lips: Trace(lips: lips(0, duration: 1.6)))).label, first)
        XCTAssertNil(fusion.match(motion: nil, lips: Trace(lips: lips(nil, duration: 1.5))))
    }

    func testAdaptationKeepsRecentConfirmedTakesAndNegatives() throws {
        var dataset = Dataset()
        let phrase = dataset.phrases[0]
        for index in 0..<(Dataset.adaptationWindow + 3) {
            var practice = take(.practice)
            practice.confirmedPhraseID = phrase.id
            practice.transcript = "\(index)"
            dataset.takes.append(practice)
        }
        var rejected = take(.practice)
        rejected.rejected = true
        dataset.takes.append(rejected)
        dataset.takes.append(take(.practice)) // Unlabeled practice takes stay out of training.

        let adapted = dataset.adaptationTakes
        XCTAssertEqual(adapted.count, Dataset.adaptationWindow + 1)
        XCTAssertEqual(adapted.first?.transcript, "3") // The oldest three aged out.
        XCTAssertEqual(dataset.adaptationCount(for: phrase.id), Dataset.adaptationWindow)
        XCTAssertTrue(adapted.contains { $0.id == rejected.id })
    }

    func testSilentOnlyFlowTrainsOnLoneSilentTakesRoundByRound() throws {
        var dataset = Dataset()
        let phrases = dataset.phrases
        XCTAssertEqual(dataset.nextPair, PairSlot(phraseID: phrases[0].id, index: 1))
        for phrase in phrases {
            var silent = take(.silent)
            silent = Take(id: silent.id, kind: .silent, phraseID: phrase.id, label: phrase.text, pairIndex: 1,
                          control: nil, controlIndex: nil, evaluationID: nil, evaluationIndex: nil,
                          recordedAt: Date(), startedAtUptime: 100, stoppedAtUptime: 102,
                          audioStartedAtUptime: nil, sampleCount: 0, observedHz: 0)
            dataset.takes.append(silent)
        }
        XCTAssertEqual(dataset.completedRounds, 1)
        XCTAssertEqual(dataset.nextPair, PairSlot(phraseID: phrases[0].id, index: 2))
        XCTAssertEqual(dataset.trainingTakes.count, phrases.count)
        dataset.recordSpoken = true // Research mode still needs the spoken half.
        XCTAssertEqual(dataset.completedRounds, 0)
        XCTAssertTrue(dataset.trainingTakes.isEmpty)
    }

    func testDetectorFindsMouthedPhraseAndTrimMatchesIt() throws {
        // Two seconds of rest, a 1.5 s phrase, then rest again, at 30 fps.
        let frames: [LipSample] = (0..<180).map { index in
            let time = Double(index) / 30
            var values = [0.3, 0.8, 0.05, 0.6, 1.8, 0.4]
            if time >= 2, time <= 3.5 {
                let wave = 0.08 * sin((time - 2) * 4 * .pi)
                values[0] += wave
                values[2] += wave
            }
            return LipSample(timestamp: 100 + time, values: values)
        }
        var detector = MouthActivityDetector()
        var segments: [(Double, Double)] = []
        for frame in frames {
            if case let .ended(start, end) = detector.add(frame, at: frame.timestamp) { segments.append((start, end)) }
        }
        XCTAssertEqual(segments.count, 1)
        let segment = try XCTUnwrap(segments.first)
        XCTAssertEqual(segment.0, 102, accuracy: 0.6)
        XCTAssertEqual(segment.1, 103.5, accuracy: 0.5)

        let trimmed = MouthActivity.trimmed(frames)
        XCTAssertEqual(try XCTUnwrap(trimmed.first).timestamp, 102, accuracy: 0.4)
        XCTAssertEqual(try XCTUnwrap(trimmed.last).timestamp, 103.5, accuracy: 0.4)
        // A take with no mouth movement is left whole.
        let still = frames.prefix(50).map { $0 }
        XCTAssertEqual(MouthActivity.trimmed(still).count, still.count)
    }

    private func motion(_ channel: Int?, duration: Double) -> [MotionSample] {
        let steps = Int(duration * 50)
        return (0...steps).map { index in
            let progress = Double(index) / Double(steps)
            let value = 0.07 * sin(progress * 4 * .pi) * sin(progress * .pi)
            return MotionSample(timestamp: 100 + Double(index) / 50,
                                rotationX: channel == 0 ? value : 0, rotationY: channel == 1 ? value : 0,
                                rotationZ: 0, accelerationX: 0, accelerationY: 0, accelerationZ: 0)
        }
    }

    private func lips(_ channel: Int?, duration: Double) -> [LipSample] {
        let steps = Int(duration * 30)
        return (0...steps).map { index in
            let progress = Double(index) / Double(steps)
            let value = 0.08 * sin(progress * 3 * .pi) * sin(progress * .pi)
            var values = [0.3, 0.8, 0.05, 0.6, 1.8, 0.4]
            if let channel { values[channel == 0 ? LipSample.opening : 1] += value }
            return LipSample(timestamp: 100 + Double(index) / 30, values: values)
        }
    }

    private func take(_ kind: TakeKind) -> Take {
        Take(id: UUID(), kind: kind, phraseID: nil, label: nil, pairIndex: nil, control: nil, controlIndex: nil,
             evaluationID: nil, evaluationIndex: nil, recordedAt: Date(), startedAtUptime: 100,
             stoppedAtUptime: 102, audioStartedAtUptime: nil, sampleCount: 101, observedHz: 50)
    }
}
