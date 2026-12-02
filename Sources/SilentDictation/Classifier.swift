import Foundation

struct Prediction: Codable {
    let phraseID: UUID?
    let text: String
    var tentative: Bool? = nil
    var alternative: String? = nil
    // Fused predictions also report what each sensor alone preferred.
    var motionText: String? = nil
    var lipText: String? = nil
    var agree: Bool? = nil

    static let unsure = Prediction(phraseID: nil, text: "Unsure")
    var displayText: String { tentative == true ? "\(text) (best guess)" : text }
}

struct ModelBundle: Codable {
    var id = UUID()
    var trainedAt = Date()
    let phrases: [Phrase]
    let trainingIDs: [UUID]
    let spoken: MotionClassifier
    let combined: MotionClassifier
    // Motion + camera model. Absent in models trained before the camera fork.
    var fusion: FusionModel? = nil
    // Bumped when lip traces change shape (2: trimmed to the active part), so old models get refit.
    static let currentLipVersion = 2
    var lipVersion: Int? = nil
    var usesLegacyClassifier: Bool { combined.calibration == nil }

    static func train(dataset: Dataset, store: DatasetStore) throws -> Self {
        let takes = dataset.trainingTakes
        var adaptedIndex = 1000
        // A take may carry AirPods motion, camera lips, or both. Each sensor trains on the takes it has.
        var motionExamples: [Example] = []
        var lipExamples: [Example] = []
        for take in takes {
            let motion = (try? store.readMotion(take.id)).flatMap { Trace($0) }
            let lips = (try? store.readLips(take.id)).flatMap { Trace(lips: $0) }
            guard motion != nil || lips != nil else {
                throw PrototypeError.message("A training recording is incomplete. Redo the affected take.")
            }
            let label: UUID?
            let pairIndex: Int?
            let kind: TakeKind
            if take.kind == .practice {
                // Confirmed practice takes join training as silent examples; rejected ones become negatives.
                adaptedIndex += 1
                label = take.rejected == true ? nil : take.confirmedPhraseID
                pairIndex = take.rejected == true ? nil : adaptedIndex
                kind = take.rejected == true ? .trainingControl : .silent
            } else {
                label = take.phraseID
                pairIndex = take.pairIndex
                kind = take.kind
            }
            let control = take.kind == .practice ? nil : take.control
            if let motion {
                motionExamples.append(Example(label: label, pairIndex: pairIndex, kind: kind, trace: motion,
                                              control: control))
            }
            if let lips {
                lipExamples.append(Example(label: label, pairIndex: pairIndex, kind: kind, trace: lips,
                                           control: control))
            }
        }
        let spoken = motionExamples.filter { $0.kind != .silent }
        let phraseIDs = Set((motionExamples + lipExamples).compactMap(\.label))
        guard phraseIDs.count >= 2 else {
            throw PrototypeError.message("Finish a pair for at least two different phrases to train.")
        }
        let phrases = dataset.phrases.filter { phraseIDs.contains($0.id) }
        return ModelBundle(phrases: phrases, trainingIDs: takes.map(\.id), spoken: MotionClassifier(spoken),
                           combined: MotionClassifier(motionExamples),
                           fusion: FusionModel(motion: motionExamples, lips: lipExamples),
                           lipVersion: currentLipVersion)
    }

    /// Motion + camera prediction. Falls back to the motion-only combined model for older bundles.
    func predictFused(_ trace: Trace?, lips: Trace?) -> Prediction {
        guard let fusion, trace != nil || lips != nil else { return predict(trace, combined: true) }
        let text: (UUID?) -> String? = { id in id.flatMap { id in phrases.first(where: { $0.id == id })?.text } }
        guard let match = fusion.match(motion: trace, lips: lips), let phrase = text(match.label) else {
            return .unsure
        }
        return Prediction(phraseID: match.label, text: phrase, tentative: match.tentative ? true : nil,
                          alternative: text(match.alternative), motionText: text(match.motionLabel),
                          lipText: text(match.lipLabel), agree: match.lipLabel == nil ? nil : match.agree)
    }

    func predict(_ trace: Trace?, combined useCombined: Bool) -> Prediction {
        guard let trace, let match = (useCombined ? combined : spoken).match(trace),
              let phrase = phrases.first(where: { $0.id == match.label }) else { return .unsure }
        let alternative = match.alternative.flatMap { id in phrases.first(where: { $0.id == id })?.text }
        return Prediction(phraseID: phrase.id, text: phrase.text,
                          tentative: match.tentative ? true : nil, alternative: alternative)
    }
}

struct Example: Codable {
    let label: UUID?
    let pairIndex: Int?
    let kind: TakeKind
    let trace: Trace
    var control: Control? = nil
    var lips: Trace? = nil

    /// The same example with its lip trace in place of motion, so a classifier can run on camera data.
    var lipExample: Example? {
        lips.map { Example(label: label, pairIndex: pairIndex, kind: kind, trace: $0, control: control) }
    }
}

struct MotionClassifier: Codable {
    struct Calibration: Codable {
        let typicalDistance: Double
        let minimumMagnitude: Double?
        let maximumMagnitude: Double?
    }

    struct Match {
        let label: UUID
        var tentative = false
        var alternative: UUID?
    }

    let examples: [Example]
    let maxDistance: Double
    // Older models have no calibration and keep the original scoring for saved evaluation rounds.
    let calibration: Calibration?

    init(_ examples: [Example]) {
        self.examples = examples
        let phrases = examples.filter { $0.label != nil }
        let shapes = phrases.map { $0.trace.relativeMotion }
        let hasSilentTakes = phrases.contains { $0.kind == .silent }
        // Calibrate on the same kind of take the model will try to recognize when one is available.
        let ownDistances = phrases.indices.compactMap { index -> Double? in
            let query = phrases[index]
            guard !hasSilentTakes || query.kind == .silent else { return nil }
            return phrases.indices.lazy
                .filter { phrases[$0].label == query.label && phrases[$0].pairIndex != query.pairIndex }
                .map { shapes[index].distance(to: shapes[$0]) * Self.templateWeight(phrases[$0], hasSilentTakes) }
                .min()
        }.sorted()
        let percentileIndex = Int((Double(max(0, ownDistances.count - 1)) * 0.85).rounded(.up))
        let typicalDistance = ownDistances.isEmpty ? 0.9 : ownDistances[percentileIndex]
        maxDistance = max(0.45, typicalDistance * 1.55)

        let magnitudes = phrases.map { $0.trace.magnitude }
        let idle = examples.filter { $0.control == .idle }.map { $0.trace.magnitude }.max()
        let head = examples.filter { $0.control == .head }.map { $0.trace.magnitude }.min()
        // Learn a motion range only where controls and phrases are separated in the training set.
        let minimum = idle.flatMap { idle in
            magnitudes.min().flatMap { $0 > idle ? ($0 + idle) / 2 : nil }
        }
        let maximum = head.flatMap { head in
            magnitudes.max().flatMap { $0 < head ? ($0 + head) / 2 : nil }
        }
        calibration = Calibration(typicalDistance: typicalDistance, minimumMagnitude: minimum, maximumMagnitude: maximum)
    }

    struct Scores {
        var byPhrase: [UUID: Double]
        var control: Double
        let typicalDistance: Double
        let maxDistance: Double

        var ranked: [(key: UUID, value: Double)] {
            byPhrase.sorted { $0.value == $1.value ? $0.key.uuidString < $1.key.uuidString : $0.value < $1.value }
        }
    }

    func match(_ trace: Trace) -> Match? {
        guard calibration != nil else { return legacyMatch(trace) }
        guard let scores = scores(trace) else { return nil }
        let ranked = scores.ranked
        guard let best = ranked.first, best.value <= maxDistance, best.value < scores.control else { return nil }
        let runnerUp = ranked.dropFirst().first
        let close = runnerUp.map { $0.value <= best.value * 1.12 + 0.002 } ?? false
        return Match(label: best.key, tentative: close || best.value > scores.typicalDistance,
                     alternative: close ? runnerUp?.key : nil)
    }

    /// Nearest template distance per phrase and to the controls, or nil when the motion-size gate rejects the take.
    func scores(_ trace: Trace) -> Scores? {
        guard let calibration else { return nil }
        let magnitude = trace.magnitude
        guard magnitude >= (calibration.minimumMagnitude ?? 0),
              magnitude <= (calibration.maximumMagnitude ?? .infinity) else { return nil }

        let shape = trace.relativeMotion
        let hasSilentTakes = examples.contains { $0.kind == .silent }
        var nearestByPhrase: [UUID: Double] = [:]
        var nearestControl = Double.infinity
        for example in examples {
            if let label = example.label {
                let distance = shape.distance(to: example.trace.relativeMotion) * Self.templateWeight(example, hasSilentTakes)
                nearestByPhrase[label] = min(nearestByPhrase[label] ?? .infinity, distance)
            } else {
                if example.control == .idle && calibration.minimumMagnitude != nil { continue }
                if example.control == .head && calibration.maximumMagnitude != nil { continue }
                nearestControl = min(nearestControl, shape.distance(to: example.trace.relativeMotion))
            }
        }
        return Scores(byPhrase: nearestByPhrase, control: nearestControl,
                      typicalDistance: calibration.typicalDistance, maxDistance: maxDistance)
    }

    private static func templateWeight(_ example: Example, _ hasSilentTakes: Bool) -> Double {
        hasSilentTakes && example.kind == .spoken ? 1.25 : 1
    }

    private func legacyMatch(_ trace: Trace) -> Match? {
        var nearestByClass: [UUID?: Double] = [:]
        for example in examples {
            let distance = trace.distance(to: example.trace)
            nearestByClass[example.label] = min(nearestByClass[example.label] ?? .infinity, distance)
        }
        let ranked = nearestByClass.sorted { $0.value < $1.value }
        guard let best = ranked.first, let label = best.key, best.value <= maxDistance else { return nil }
        if ranked.count > 1 && ranked[1].value <= best.value * 1.12 + 0.002 { return nil }
        return Match(label: label)
    }
}

struct Trace: Codable {
    static let steps = 40
    static let motionScale: [Double] = [0.10, 0.10, 0.10, 0.015, 0.015, 0.015]
    // Emphasize rotation over acceleration when comparing motion shape.
    static let motionEmphasis: [Double] = [2.5, 2.5, 2.5, 1, 1, 1]
    private let values: [Double]
    let channels: Int
    private let emphasis: [Double]

    private enum CodingKeys: String, CodingKey { case values, channels, emphasis }

    // Traces saved before the camera fork have no channel metadata and are always 6-channel motion.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        values = try container.decode([Double].self, forKey: .values)
        channels = try container.decodeIfPresent(Int.self, forKey: .channels) ?? 6
        emphasis = try container.decodeIfPresent([Double].self, forKey: .emphasis) ?? Self.motionEmphasis
    }

    private init(values: [Double], channels: Int, emphasis: [Double]) {
        self.values = values
        self.channels = channels
        self.emphasis = emphasis
    }

    var magnitude: Double { Self.rms(values) }

    var relativeMotion: Trace {
        let radius = 7
        let centered = values.indices.map { index in
            let step = index / channels
            let channel = index % channels
            let window = max(0, step - radius)...min(Self.steps - 1, step + radius)
            let mean = window.reduce(0.0) { $0 + values[$1 * channels + channel] } / Double(window.count)
            // Remove slower drift before comparing shape.
            return (values[index] - mean) * emphasis[channel]
        }
        let amplitude = max(0.025, Self.rms(centered))
        return Trace(values: centered.map { $0 / amplitude }, channels: channels, emphasis: emphasis)
    }

    private static func rms(_ values: [Double]) -> Double {
        (values.reduce(0.0) { $0 + $1 * $1 } / Double(values.count)).squareRoot()
    }

    init?(_ raw: [MotionSample]) {
        self.init(times: raw.map(\.timestamp), rows: raw.map(\.values), scale: Self.motionScale,
                  emphasis: Self.motionEmphasis, maxGap: 0.25)
    }

    /// Resamples any multichannel time series to a fixed number of steps, scaled and centered per channel.
    init?(times: [Double], rows: [[Double]], scale: [Double], emphasis: [Double], maxGap: Double) {
        let channels = scale.count
        guard times.count == rows.count, rows.count >= 8, emphasis.count == channels,
              rows.allSatisfy({ $0.count == channels }), let first = times.first, let last = times.last,
              last - first >= 0.35 else { return nil }
        var previous = first
        for time in times.dropFirst() {
            let gap = time - previous
            guard gap > 0, gap <= maxGap else { return nil }
            previous = time
        }
        let pad = min(0.08, (last - first) * 0.06)
        let start = first + pad
        let end = last - pad
        var resampled = [Double]()
        var right = 1
        for step in 0..<Self.steps {
            let time = start + (end - start) * Double(step) / Double(Self.steps - 1)
            while right < times.count - 1 && times[right] < time { right += 1 }
            let fraction = (time - times[right - 1]) / (times[right] - times[right - 1])
            for channel in 0..<channels {
                let a = rows[right - 1][channel]
                let b = rows[right][channel]
                resampled.append((a + (b - a) * fraction) / scale[channel])
            }
        }
        var centered = resampled
        for channel in 0..<channels {
            let indices = stride(from: channel, to: resampled.count, by: channels)
            let mean = indices.reduce(0.0) { $0 + resampled[$1] } / Double(Self.steps)
            for index in indices {
                let left = max(channel, index - channels)
                let right = min(channel + (Self.steps - 1) * channels, index + channels)
                centered[index] = (resampled[left] + 2 * resampled[index] + resampled[right]) / 4 - mean
            }
        }
        self.init(values: centered, channels: channels, emphasis: emphasis)
    }

    func distance(to other: Trace) -> Double {
        guard channels == other.channels, values.count == other.values.count else { return .infinity }
        // Banded dynamic time warping compensates for uneven speaking or mouthing speed.
        let n = Self.steps
        let width = 9
        let penalty = 0.004
        var previous = [Double](repeating: .infinity, count: n + 1)
        previous[0] = 0
        for i in 1...n {
            var current = [Double](repeating: .infinity, count: n + 1)
            let a = (i - 1) * channels
            for j in max(1, i - width)...min(n, i + width) {
                let b = (j - 1) * channels
                var cost = 0.0
                for k in 0..<channels {
                    let delta = values[a + k] - other.values[b + k]
                    cost += delta * delta
                }
                current[j] = cost / Double(channels)
                    + min(previous[j - 1], min(previous[j], current[j - 1]) + penalty)
            }
            previous = current
        }
        return (previous[n] / Double(n)).squareRoot()
    }
}
