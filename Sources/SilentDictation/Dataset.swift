import Foundation

struct Phrase: Codable, Identifiable {
    var id = UUID()
    let text: String
}

enum TakeKind: String, Codable {
    case spoken, silent, trainingControl, evaluation, practice
}

enum Control: String, Codable {
    case idle, head
    var title: String { self == .idle ? "Stay still" : "Move your head normally" }
    var instruction: String {
        self == .idle ? "Press Space, then keep your mouth and head relaxed. It stops by itself."
            : "Press Space, then gently turn, nod, or look around. It stops by itself."
    }
}

struct PairSlot: Hashable, Codable {
    let phraseID: UUID
    let index: Int
}

struct Take: Codable, Identifiable {
    let id: UUID
    let kind: TakeKind
    let phraseID: UUID?
    let label: String?
    let pairIndex: Int?
    let control: Control?
    let controlIndex: Int?
    let evaluationID: UUID?
    let evaluationIndex: Int?
    let recordedAt: Date
    let startedAtUptime: Double
    let stoppedAtUptime: Double
    let audioStartedAtUptime: Double?
    let sampleCount: Int
    let observedHz: Double
    var transcript: String?
    var transcriptionError: String?
    var supersededBy: UUID?
    // Camera frames captured with the take, if the camera was tracking a face.
    var lipSampleCount: Int?
    // Continual calibration: a practice take the user (or a confident agreeing prediction) labeled.
    var confirmedPhraseID: UUID?
    var autoConfirmed: Bool?
    var rejected: Bool?
}

struct Trial: Codable {
    let phrase: Phrase?
    let control: Control?
    var title: String { phrase?.text ?? control?.title ?? "" }
}

struct TrialResult: Codable {
    let takeID: UUID
    let spoken: Prediction
    let combined: Prediction
    var fused: Prediction? = nil
}

struct Evaluation: Codable, Identifiable {
    var id = UUID()
    var startedAt = Date()
    let modelID: UUID
    let trials: [Trial]
    var results: [TrialResult] = []
    var finished: Bool { results.count == trials.count }
}

struct Dataset: Codable {
    static let pairGoal = 5
    static let phraseLimit = 2...30
    /// Most recent confirmed practice takes kept per phrase. Older ones age out so the model tracks drift.
    static let adaptationWindow = 6
    static let trainingControls: [Control] = [.idle, .head, .idle, .head]
    static let defaultPhrases = [
        "Go ahead", "Stand by", "Say again", "All clear", "Copy that", "On my way"
    ]

    var phrases = defaultPhrases.map { Phrase(text: $0) }
    var takes: [Take] = []
    var evaluations: [Evaluation] = []
    var modelID: UUID?
    /// The original research flow: say each phrase aloud before mouthing it, and train on complete pairs.
    /// Off by default: silent takes alone are enough to recognize silent speech.
    var recordSpoken: Bool?
    var spokenPairs: Bool { recordSpoken == true }

    func take(in slot: PairSlot, kind: TakeKind) -> Take? {
        takes.first {
            $0.supersededBy == nil && $0.kind == kind &&
            $0.phraseID == slot.phraseID && $0.pairIndex == slot.index
        }
    }

    func complete(_ slot: PairSlot) -> Bool {
        take(in: slot, kind: .silent) != nil && (!spokenPairs || take(in: slot, kind: .spoken) != nil)
    }

    /// The round every phrase has finished, so the guide can say where you are.
    var completedRounds: Int {
        (1...Self.pairGoal).prefix { index in
            phrases.allSatisfy { complete(PairSlot(phraseID: $0.id, index: index)) }
        }.count
    }

    func pairCount(for phraseID: UUID) -> Int {
        (1...Self.pairGoal).filter { complete(PairSlot(phraseID: phraseID, index: $0)) }.count
    }

    /// Round by round: every phrase once, then every phrase again, so a usable model exists early.
    var nextPair: PairSlot? {
        for index in 1...Self.pairGoal {
            for phrase in phrases {
                let slot = PairSlot(phraseID: phrase.id, index: index)
                if !complete(slot) { return slot }
            }
        }
        return nil
    }

    func trainingControl(_ index: Int) -> Take? {
        takes.first {
            $0.kind == .trainingControl && $0.controlIndex == index && $0.supersededBy == nil
        }
    }

    var nextControl: Int? {
        Self.trainingControls.indices.first { trainingControl($0) == nil }
    }

    var trainingTakes: [Take] {
        var examples: [Take] = []
        for phrase in phrases {
            for index in 1...Self.pairGoal {
                let slot = PairSlot(phraseID: phrase.id, index: index)
                if spokenPairs {
                    if let spoken = take(in: slot, kind: .spoken), let silent = take(in: slot, kind: .silent) {
                        examples.append(contentsOf: [spoken, silent])
                    }
                } else if let silent = take(in: slot, kind: .silent) {
                    examples.append(silent)
                }
            }
        }
        examples.append(contentsOf: Self.trainingControls.indices.compactMap(trainingControl))
        return examples + adaptationTakes
    }

    var adaptationTakes: [Take] {
        let practice = takes.filter { $0.kind == .practice && $0.supersededBy == nil }
        var recent = phrases.flatMap { phrase in
            practice.filter { $0.rejected != true && $0.confirmedPhraseID == phrase.id }.suffix(Self.adaptationWindow)
        }
        recent += practice.filter { $0.rejected == true }.suffix(Self.adaptationWindow)
        return recent
    }

    func adaptationCount(for phraseID: UUID) -> Int {
        adaptationTakes.filter { $0.confirmedPhraseID == phraseID && $0.rejected != true }.count
    }
}

struct DatasetStore {
    let folder: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Silent Dictation", isDirectory: true)
    }

    init(folder: URL = Self.defaultFolder) {
        self.folder = folder
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func load() throws -> Dataset {
        try ensureFolders()
        if !FileManager.default.fileExists(atPath: manifest.path) {
            let dataset = Dataset()
            try save(dataset)
            return dataset
        }
        return try decoder.decode(Dataset.self, from: Data(contentsOf: manifest))
    }

    func save(_ dataset: Dataset) throws {
        try encoder.encode(dataset).write(to: manifest, options: .atomic)
    }

    func audioURL(_ id: UUID) -> URL { recordings.appendingPathComponent("\(id.uuidString).wav") }
    private func motionURL(_ id: UUID) -> URL { recordings.appendingPathComponent("\(id.uuidString).motion.json") }
    private func lipsURL(_ id: UUID) -> URL { recordings.appendingPathComponent("\(id.uuidString).lips.json") }

    func writeLips(_ samples: [LipSample], id: UUID) throws {
        try encoder.encode(samples).write(to: lipsURL(id), options: .atomic)
    }

    func readLips(_ id: UUID) throws -> [LipSample] {
        try decoder.decode([LipSample].self, from: Data(contentsOf: lipsURL(id)))
    }
    private func modelURL(_ id: UUID) -> URL { models.appendingPathComponent("\(id.uuidString).json") }

    func writeMotion(_ samples: [MotionSample], id: UUID) throws {
        try encoder.encode(samples).write(to: motionURL(id), options: .atomic)
    }

    func readMotion(_ id: UUID) throws -> [MotionSample] {
        try decoder.decode([MotionSample].self, from: Data(contentsOf: motionURL(id)))
    }

    func writeModel(_ model: ModelBundle) throws {
        try encoder.encode(model).write(to: modelURL(model.id), options: .atomic)
    }

    func readModel(_ id: UUID) throws -> ModelBundle {
        try decoder.decode(ModelBundle.self, from: Data(contentsOf: modelURL(id)))
    }

    func removeUncommittedFiles(_ id: UUID) {
        try? FileManager.default.removeItem(at: audioURL(id))
        try? FileManager.default.removeItem(at: motionURL(id))
        try? FileManager.default.removeItem(at: lipsURL(id))
    }

    private var manifest: URL { folder.appendingPathComponent("dataset.json") }
    private var recordings: URL { folder.appendingPathComponent("recordings", isDirectory: true) }
    private var models: URL { folder.appendingPathComponent("models", isDirectory: true) }

    private func ensureFolders() throws {
        for directory in [folder, recordings, models] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
        }
    }
}

enum PrototypeError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self {
        case let .message(message): return message
        }
    }
}
