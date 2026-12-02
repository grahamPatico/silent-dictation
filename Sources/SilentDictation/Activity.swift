import Foundation

/// How much the mouth is moving, from the spread of lip height, opening, and width over a short
/// window. Frame-to-frame differences are too noisy with Vision landmarks; the spread is steady:
/// about 0.06–0.1 at rest and 0.5–1.5 while mouthing in recorded takes.
enum MouthActivity {
    static let window = 0.35
    static let on = 0.3
    static let off = 0.18
    private static let channels = [0, 2, 1]

    static func level<S: Collection>(_ samples: S) -> Double where S.Element == LipSample {
        guard samples.count >= 3 else { return 0 }
        let count = Double(samples.count)
        return channels.reduce(0.0) { total, channel in
            let mean = samples.reduce(0.0) { $0 + $1.values[channel] } / count
            let variance = samples.reduce(0.0) { $0 + ($1.values[channel] - mean) * ($1.values[channel] - mean) } / count
            return total + variance.squareRoot() / LipSample.scale[channel]
        } / Double(channels.count)
    }

    /// Cuts a take down to the part where the mouth moved, so takes started early or stopped late
    /// (or captured hands-free) all line up. Takes without clear movement are returned whole.
    static func trimmed(_ samples: [LipSample]) -> [LipSample] {
        guard samples.count >= 8 else { return samples }
        var levels = [Double]()
        var low = 0
        var high = 0
        for sample in samples {
            while samples[low].timestamp < sample.timestamp - window / 2 { low += 1 }
            while high < samples.count - 1 && samples[high + 1].timestamp <= sample.timestamp + window / 2 { high += 1 }
            levels.append(level(samples[low...high]))
        }
        guard let peak = levels.max(), peak >= on else { return samples }
        let threshold = max(off, peak * 0.25)
        guard let first = levels.firstIndex(where: { $0 >= threshold }),
              let last = levels.lastIndex(where: { $0 >= threshold }) else { return samples }
        let start = samples[first].timestamp - 0.15
        let end = samples[last].timestamp + 0.15
        let cut = samples.filter { $0.timestamp >= start && $0.timestamp <= end }
        guard cut.count >= 8, let a = cut.first, let b = cut.last, b.timestamp - a.timestamp >= 0.4 else { return samples }
        return cut
    }
}

/// Finds mouthed phrases in the live camera stream: starts when the mouth begins moving and ends
/// once it has been still for a moment. Times are arrival times on the caller's clock.
struct MouthActivityDetector {
    enum Event: Equatable {
        case none, started, discarded
        case ended(start: Double, end: Double)
    }

    static let quietToEnd = 0.6
    static let minimumLength = 0.6
    static let maximumLength = 6.0

    private var recent: [(time: Double, sample: LipSample)] = []
    private var startedAt: Double?
    private var lastAbove = 0.0
    var isActive: Bool { startedAt != nil }

    mutating func reset() {
        recent.removeAll(keepingCapacity: true)
        startedAt = nil
    }

    mutating func add(_ sample: LipSample, at time: Double) -> Event {
        if let last = recent.last, time - last.time > 0.5 {
            // The face left the frame; whatever was in progress is unusable.
            let wasActive = isActive
            reset()
            recent.append((time, sample))
            return wasActive ? .discarded : .none
        }
        recent.append((time, sample))
        recent.removeAll { $0.time < time - MouthActivity.window }
        guard recent.count >= 5 else { return .none }
        let level = MouthActivity.level(recent.map(\.sample))
        if let start = startedAt {
            if level >= MouthActivity.off { lastAbove = time }
            guard time - lastAbove >= Self.quietToEnd || time - start >= Self.maximumLength else { return .none }
            startedAt = nil
            let end = min(time, lastAbove + 0.2)
            return end - start >= Self.minimumLength ? .ended(start: start, end: end) : .discarded
        }
        if level >= MouthActivity.on {
            // Reach back past the detection window so the first syllable is included.
            startedAt = time - MouthActivity.window - 0.15
            lastAbove = time
            return .started
        }
        return .none
    }
}
