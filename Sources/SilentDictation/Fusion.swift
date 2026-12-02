import Foundation

/// Combines the AirPods motion classifier with a lip classifier from the camera.
///
/// Each sensor scores every phrase on its own, distances are normalized by that sensor's typical
/// same-phrase distance, and the two are averaged with weights learned from how well each sensor
/// alone recognized the training set (leave-one-out). Retraining with new confirmed takes updates
/// thresholds and weights, which is the continual calibration loop.
struct FusionModel: Codable {
    struct Match {
        let label: UUID
        var tentative = false
        var alternative: UUID?
        var motionLabel: UUID?
        var lipLabel: UUID?
        var agree: Bool { motionLabel != nil && motionLabel == lipLabel }
    }

    // Either sensor may be missing: AirPods-only, camera-only, or both.
    let motion: MotionClassifier?
    let lips: MotionClassifier?
    /// Leave-one-out top-1 accuracy of each sensor alone on the silent training takes.
    let motionAccuracy: Double?
    let lipAccuracy: Double?

    var motionWeight: Double { motionAccuracy.map(Self.weight) ?? 0 }
    var lipWeight: Double { lipAccuracy.map(Self.weight) ?? 0 }

    /// Examples carrying both sensors; lip traces come from each example's `lips`.
    init(_ examples: [Example]) {
        self.init(motion: examples, lips: examples.compactMap(\.lipExample))
    }

    init(motion motionExamples: [Example], lips lipExamples: [Example]) {
        motion = Set(motionExamples.compactMap(\.label)).count >= 2 ? MotionClassifier(motionExamples) : nil
        lips = Set(lipExamples.compactMap(\.label)).count >= 2 ? MotionClassifier(lipExamples) : nil
        motionAccuracy = motion == nil ? nil : Self.leaveOneOutAccuracy(motionExamples)
        lipAccuracy = lips == nil ? nil : Self.leaveOneOutAccuracy(lipExamples)
    }

    private static func weight(_ accuracy: Double) -> Double {
        let clamped = min(1, max(0.1, accuracy))
        return clamped * clamped
    }

    static func leaveOneOutAccuracy(_ examples: [Example]) -> Double {
        let labeled = examples.filter { $0.label != nil }
        let shapes = labeled.map { $0.trace.relativeMotion }
        let silent = labeled.indices.filter { labeled[$0].kind == .silent }
        let queries = silent.isEmpty ? Array(labeled.indices) : silent
        var total = 0
        var correct = 0
        for i in queries {
            var best = Double.infinity
            var guess: UUID?
            for j in labeled.indices where j != i {
                // Skip the other half of the same spoken/silent pair, which is nearly a duplicate.
                if labeled[j].label == labeled[i].label, let pair = labeled[i].pairIndex,
                   labeled[j].pairIndex == pair { continue }
                let distance = shapes[i].distance(to: shapes[j])
                if distance < best { best = distance; guess = labeled[j].label }
            }
            guard guess != nil else { continue }
            total += 1
            if guess == labeled[i].label { correct += 1 }
        }
        return total == 0 ? 0.5 : Double(correct) / Double(total)
    }

    func match(motion motionTrace: Trace?, lips lipTrace: Trace?) -> Match? {
        var parts: [(scores: MotionClassifier.Scores, weight: Double)] = []
        var rejectWeight = 0.0
        var motionScores: MotionClassifier.Scores?
        if let motion, let motionTrace {
            motionScores = motion.scores(motionTrace)
            if let motionScores { parts.append((motionScores, motionWeight)) } else { rejectWeight += motionWeight }
        }
        var lipScores: MotionClassifier.Scores?
        if let lips, let lipTrace {
            lipScores = lips.scores(lipTrace)
            if let lipScores { parts.append((lipScores, lipWeight)) } else { rejectWeight += lipWeight }
        }
        // Idle and ordinary head movement are rejected by whichever sensor is trusted more.
        let acceptWeight = parts.reduce(0) { $0 + $1.weight }
        guard acceptWeight > 0, acceptWeight > rejectWeight else { return nil }

        func normalized(_ distance: Double, _ scores: MotionClassifier.Scores) -> Double {
            distance / max(0.05, scores.typicalDistance)
        }
        let labels = Set(parts.flatMap { $0.scores.byPhrase.keys })
        var fused: [UUID: Double] = [:]
        for label in labels {
            fused[label] = parts.reduce(0) { sum, part in
                // A phrase one sensor never saw gets that sensor's rejection distance.
                let distance = part.scores.byPhrase[label] ?? part.scores.maxDistance * 1.5
                return sum + part.weight * normalized(distance, part.scores)
            } / acceptWeight
        }
        let control = parts.reduce(0) { $0 + $1.weight * normalized($1.scores.control, $1.scores) } / acceptWeight
        let limit = parts.reduce(0) { $0 + $1.weight * normalized($1.scores.maxDistance, $1.scores) } / acceptWeight
        let ranked = fused.sorted {
            $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value < $1.value
        }
        guard let best = ranked.first, best.value <= limit, best.value < control else { return nil }
        let runnerUp = ranked.dropFirst().first
        let close = runnerUp.map { $0.value <= best.value * 1.12 + 0.002 } ?? false
        return Match(label: best.key, tentative: close || best.value > 1, alternative: close ? runnerUp?.key : nil,
                     motionLabel: motionScores?.ranked.first?.key, lipLabel: lipScores?.ranked.first?.key)
    }
}
