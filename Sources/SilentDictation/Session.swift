import AppKit
import AVFoundation
import Foundation

enum Section: String, CaseIterable, Identifiable {
    case collect = "Teach"
    case practice = "Write"
    case evaluate = "Test"
    var id: Self { self }
}

enum Prompt {
    case pair(Phrase, PairSlot, TakeKind)
    case control(Int)
    case practice
    case evaluation(UUID, Int, Trial)

    var usesMicrophone: Bool {
        if case .pair(_, _, .spoken) = self { return true }
        return false
    }

    var title: String {
        switch self {
        case let .pair(phrase, _, _): return phrase.text
        case let .control(index): return Dataset.trainingControls[index].title
        case .practice: return "Mouth any phrase"
        case let .evaluation(_, _, trial): return trial.title
        }
    }

    var modeTitle: String {
        if usesMicrophone { return "SAY IT ALOUD" }
        switch self {
        case .control: return "CALIBRATION"
        case let .evaluation(_, _, trial) where trial.control != nil: return "CALIBRATION"
        default:
            return "MOUTH IT SILENTLY"
        }
    }

    var instruction: String {
        switch self {
        case .pair(_, _, .spoken): return "Use your normal speaking voice. Stop after saying the phrase once."
        case .pair: return "Shape the words with your lips and jaw without voicing them."
        case let .control(index): return Dataset.trainingControls[index].instruction
        case .practice: return "Silently mouth one of your trained phrases once."
        case let .evaluation(_, _, trial):
            return trial.control?.instruction ?? "Silently mouth the displayed phrase once."
        }
    }
}

private struct Capture {
    let id: UUID
    let prompt: Prompt
    let startedAt: Date
    let startedAtUptime: Double
    let audioStartedAtUptime: Double?
    let recorder: AVAudioRecorder?
    // Whether AirPods motion was streaming at the start; camera-only takes don't stop when motion drops.
    let usesMotion: Bool
    var samples: [MotionSample] = []
    var lipSamples: [LipSample] = []
}

@MainActor
final class Session: ObservableObject {
    @Published private(set) var dataset = Dataset()
    @Published private(set) var motion: MotionState = .checking
    @Published private(set) var camera: CameraState = .off
    @Published private(set) var whistleStatus = "Checking local Whistle…"
    @Published private(set) var whistleReady = false
    @Published private(set) var model: ModelBundle?
    @Published private(set) var evaluationModel: ModelBundle?
    @Published private(set) var loadingError: String?
    @Published private(set) var message: String?
    @Published private(set) var recordingAt: Date?
    @Published private(set) var isTraining = false
    @Published private(set) var isRequestingMic = false
    @Published private(set) var practiceResult: Prediction?
    @Published private(set) var practiceTakeID: UUID?
    /// Recognized phrases written out in Try it, with the practice take each came from.
    @Published private(set) var composed: [(text: String, takeID: UUID)] = []
    @Published private(set) var isAdapting = false
    @Published var autoAdapt = true
    @Published private(set) var transcribing = Set<UUID>()
    @Published private(set) var selectedPair: PairSlot?
    @Published private(set) var pairKind: TakeKind = .spoken
    @Published private(set) var selectedControl: Int?
    @Published var section: Section = .collect

    let store: DatasetStore
    private let feed = MotionFeed()
    let cameraFeed = CameraFeed()
    private var adaptPending = false
    /// Capture phrases automatically from mouth movement instead of pressing Space.
    @Published var handsFree: Bool = UserDefaults.standard.object(forKey: "handsFree") as? Bool ?? true {
        didSet { UserDefaults.standard.set(handsFree, forKey: "handsFree") }
    }
    @Published private(set) var mouthActive = false
    private var detector = MouthActivityDetector()
    private var lipBuffer: [(time: Double, sample: LipSample)] = []
    private var motionBuffer: [(time: Double, sample: MotionSample)] = []
    private var quietUntil = 0.0
    private static let archived = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
    private var capture: Capture?
    private var autoStop: Timer?
    private var runtime: WhistleRuntime?

    init(store: DatasetStore = DatasetStore()) {
        self.store = store
        do {
            dataset = try store.load()
            if let id = dataset.modelID { model = try? store.readModel(id) }
            if let evaluation = activeEvaluation {
                evaluationModel = try? store.readModel(evaluation.modelID)
            }
            moveToNextCollection()
        } catch {
            loadingError = "Could not open the local dataset. \(error.localizedDescription)"
        }
    }

    func start() {
        feed.onState = { [weak self] state in
            guard let self else { return }
            self.motion = state
            if state.rate == nil, self.capture?.usesMotion == true, self.camera.rate == nil {
                self.cancelRecording("The AirPods stream stopped. Reconnect them and redo this take.")
            }
        }
        feed.onSample = { [weak self] sample in
            guard let self else { return }
            self.capture?.samples.append(sample)
            let now = ProcessInfo.processInfo.systemUptime
            self.motionBuffer.append((now, sample))
            if let first = self.motionBuffer.first, now - first.time > 12 {
                self.motionBuffer.removeAll { $0.time < now - 10 }
            }
        }
        feed.start()
        cameraFeed.onState = { [weak self] state in self?.camera = state }
        cameraFeed.onSample = { [weak self] sample in self?.receiveLips(sample) }
        cameraFeed.start()
        if runtime == nil { checkWhistle() }
        // Models from before the camera fork have no fusion model; refit them from the saved takes.
        if let currentModel, currentModel.usesLegacyClassifier || currentModel.fusion == nil { train() }
        else if let model, model.lipVersion != ModelBundle.currentLipVersion { adapt() }
    }

    func retryMotion() { feed.retry() }

    func displayMotion() -> [MotionSample] { feed.displaySamples() }

    func displayLips() -> [LipSample] { cameraFeed.displaySamples() }

    func checkWhistle() {
        whistleStatus = "Checking transcription…"
        Task {
            // Prefer the original project's local Whistle runtime when it is installed.
            if let local = try? WhistleRuntime.installed(),
               (try? await Task.detached(priority: .userInitiated) { try local.check() }.value) != nil {
                runtime = local
                whistleStatus = "Whistle ready · local"
            } else if await AppleSpeech.authorize(), AppleSpeech.recognizer != nil {
                whistleStatus = AppleSpeech.recognizer?.supportsOnDeviceRecognition == true
                    ? "Apple speech ready · on-device" : "Apple speech ready"
            } else {
                whistleReady = false
                whistleStatus = "Transcripts off. Allow Speech Recognition in System Settings → Privacy & Security. Recording still works."
                return
            }
            whistleReady = true
            for take in dataset.takes where take.kind == .spoken && take.supersededBy == nil &&
                take.transcript == nil && take.transcriptionError == nil {
                transcribe(take.id)
            }
        }
    }

    var activeEvaluation: Evaluation? { dataset.evaluations.last(where: { !$0.finished }) }
    var latestEvaluation: Evaluation? { dataset.evaluations.last }
    var currentModel: ModelBundle? {
        guard let model, model.trainingIDs == dataset.trainingTakes.map(\.id) else { return nil }
        return model
    }
    var canEvaluate: Bool { currentModel?.phrases.count == dataset.phrases.count }
    var isBusy: Bool { recordingAt != nil || isTraining || isRequestingMic }
    var pairedCount: Int { dataset.phrases.reduce(0) { $0 + dataset.pairCount(for: $1.id) } }
    var controlCount: Int { Dataset.trainingControls.indices.filter { dataset.trainingControl($0) != nil }.count }
    var trainedPhraseCount: Int { dataset.phrases.filter { dataset.pairCount(for: $0.id) > 0 }.count }
    var canTrain: Bool { trainedPhraseCount >= 2 && !isBusy && loadingError == nil }

    var prompt: Prompt? {
        switch section {
        case .collect:
            if let selectedPair, let phrase = dataset.phrases.first(where: { $0.id == selectedPair.phraseID }) {
                return .pair(phrase, selectedPair, pairKind)
            }
            if let selectedControl { return .control(selectedControl) }
            return nil
        // Practice keeps using the latest model while it retrains in the background.
        case .practice: return model == nil ? nil : .practice
        case .evaluate:
            guard evaluationModel != nil, let evaluation = activeEvaluation else { return nil }
            let index = evaluation.results.count
            return .evaluation(evaluation.id, index, evaluation.trials[index])
        }
    }

    var canRecord: Bool {
        if recordingAt != nil { return true }
        // Either sensor is enough: AirPods motion, the camera, or both.
        guard let prompt, !isBusy, loadingError == nil, motion.rate != nil || camera.rate != nil else { return false }
        // The transcript is only a review aid (the displayed phrase is the label), so spoken takes
        // record without the optional local Whistle runtime.
        _ = prompt
        return true
    }

    var displayedSpoken: Take? {
        if let selectedPair, let take = dataset.take(in: selectedPair, kind: .spoken) { return take }
        return dataset.takes.last { $0.kind == .spoken && $0.supersededBy == nil }
    }

    var lastCompletedPair: PairSlot? {
        for take in dataset.takes.reversed() where take.kind == .silent && take.supersededBy == nil {
            if let phraseID = take.phraseID, let index = take.pairIndex,
               dataset.phrases.contains(where: { $0.id == phraseID }) {
                return PairSlot(phraseID: phraseID, index: index)
            }
        }
        return nil
    }

    func selectPhrase(_ phraseID: UUID) {
        let index = (1...Dataset.pairGoal).first {
            !dataset.complete(PairSlot(phraseID: phraseID, index: $0))
        } ?? 1
        selectPair(PairSlot(phraseID: phraseID, index: index))
    }

    func selectPair(_ slot: PairSlot) {
        guard !isBusy else { return }
        selectedControl = nil
        selectedPair = slot
        pairKind = dataset.spokenPairs && dataset.take(in: slot, kind: .spoken) == nil ? .spoken : .silent
        message = nil
    }

    func armRedo(_ kind: TakeKind) {
        guard !isBusy, let selectedPair, dataset.take(in: selectedPair, kind: kind) != nil else { return }
        pairKind = kind
        message = "Press Space to replace this \(kind.rawValue) take."
    }

    func selectControl(_ index: Int) {
        guard !isBusy else { return }
        selectedPair = nil
        selectedControl = index
        message = nil
    }

    func moveToNextCollection() {
        // Calibration controls come right after the first round, so idle and head motion are learned early.
        if dataset.completedRounds >= 1, let index = dataset.nextControl { selectControl(index) }
        else if let slot = dataset.nextPair { selectPair(slot) }
        else if let index = dataset.nextControl { selectControl(index) }
        else { selectedPair = nil; selectedControl = nil }
    }

    func savePhrases(_ inputs: [String]) throws {
        guard !isBusy else { return }
        let texts = inputs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let keys = texts.map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        guard Dataset.phraseLimit.contains(texts.count), texts.allSatisfy({ $0.count <= 80 }),
              Set(keys).count == texts.count else {
            throw PrototypeError.message("Enter \(Dataset.phraseLimit.lowerBound)–\(Dataset.phraseLimit.upperBound) distinct words or phrases of up to 80 characters.")
        }
        var updated = dataset
        // Unchanged phrases keep their recordings, even if they moved in the list.
        updated.phrases = texts.map { text in dataset.phrases.first(where: { $0.text == text }) ?? Phrase(text: text) }
        try commit(updated)
        moveToNextCollection()
    }

    func toggleRecording() {
        if capture != nil { finishRecording(); return }
        guard let prompt, canRecord else { return }
        message = nil
        if prompt.usesMicrophone {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: beginRecording(prompt)
            case .notDetermined:
                isRequestingMic = true
                Task {
                    let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                    isRequestingMic = false
                    guard allowed else {
                        message = Self.microphonePermissionMessage
                        return
                    }
                    guard motion.rate != nil || camera.rate != nil else { return }
                    message = "Microphone allowed. Press Space when you’re ready."
                }
            default: message = Self.microphonePermissionMessage
            }
        } else {
            beginRecording(prompt)
        }
    }

    private static let microphonePermissionMessage = "Allow Silent Dictation in System Settings → Privacy & Security → Microphone."

    // MARK: Hands-free capture

    /// The prompt hands-free capture would record right now, if it is on and possible.
    private var handsFreePrompt: Prompt? {
        guard handsFree, camera.rate != nil, capture == nil, !isTraining, !isRequestingMic,
              loadingError == nil, let prompt else { return nil }
        switch prompt {
        case .pair(_, _, .silent), .practice: return prompt
        default: return nil
        }
    }

    var handsFreeActive: Bool { handsFreePrompt != nil }

    private func receiveLips(_ sample: LipSample) {
        capture?.lipSamples.append(sample)
        let now = ProcessInfo.processInfo.systemUptime
        lipBuffer.append((now, sample))
        if let first = lipBuffer.first, now - first.time > 12 { lipBuffer.removeAll { $0.time < now - 10 } }
        guard handsFreePrompt != nil, now >= quietUntil else {
            detector.reset()
            if mouthActive { mouthActive = false }
            return
        }
        switch detector.add(sample, at: now) {
        case .none: break
        case .started: mouthActive = true
        case .discarded: mouthActive = false
        case let .ended(start, end):
            mouthActive = false
            captureSegment(from: start, to: end, now: now)
        }
    }

    private func captureSegment(from start: Double, to end: Double, now: Double) {
        guard let prompt = handsFreePrompt else { return }
        var recording = Capture(id: UUID(), prompt: prompt, startedAt: Date().addingTimeInterval(start - now),
                                startedAtUptime: start, audioStartedAtUptime: nil, recorder: nil,
                                usesMotion: motion.rate != nil)
        recording.lipSamples = lipBuffer.filter { $0.time >= start && $0.time <= end }.map(\.sample)
        recording.samples = motionBuffer.filter { $0.time >= start && $0.time <= end }.map(\.sample)
        // A short pause so reading the next prompt is not captured as a phrase.
        quietUntil = now + 0.8
        finish(recording, stopUptime: end, handsFree: true)
    }

    var canUndo: Bool { !isBusy && lastCollectedIndex != nil }

    private var lastCollectedIndex: Int? {
        dataset.takes.lastIndex {
            $0.supersededBy == nil && ($0.kind == .silent || $0.kind == .spoken || $0.kind == .trainingControl)
        }
    }

    /// Removes the most recent teaching take, for a slip or a false hands-free capture.
    func undoLastTake() {
        guard !isBusy, let index = lastCollectedIndex else { return }
        var updated = dataset
        updated.takes[index].supersededBy = Self.archived
        let name = updated.takes[index].label ?? updated.takes[index].control?.title ?? "take"
        do { try commit(updated) } catch { message = error.localizedDescription; return }
        moveToNextCollection()
        message = "Removed the last take (\(name))."
        adapt()
    }

    private func beginRecording(_ prompt: Prompt) {
        let id = UUID()
        let startedAt = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        do {
            let recorder = try prompt.usesMicrophone ? startMicrophone(at: store.audioURL(id)) : nil
            let audioStart = recorder.map { _ in ProcessInfo.processInfo.systemUptime }
            capture = Capture(id: id, prompt: prompt, startedAt: startedAt, startedAtUptime: uptime,
                              audioStartedAtUptime: audioStart, recorder: recorder, usesMotion: motion.rate != nil)
            recordingAt = startedAt
            // Calibration takes time themselves; other takes stop on Space, or after 12 seconds.
            var limit = 12.0
            if case .control = prompt { limit = 2.5 }
            autoStop = Timer.scheduledTimer(withTimeInterval: limit, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.finishRecording() }
            }
        } catch {
            store.removeUncommittedFiles(id)
            message = error.localizedDescription
        }
    }

    private func endRecording() -> Capture? {
        let previous = capture
        capture = nil
        recordingAt = nil
        autoStop?.invalidate()
        autoStop = nil
        previous?.recorder?.stop()
        return previous
    }

    func cancelRecording(_ reason: String = "Take canceled. Press Space when you’re ready to try again.") {
        guard let recording = endRecording() else { return }
        store.removeUncommittedFiles(recording.id)
        message = reason
    }

    private func finishRecording() {
        let stopUptime = ProcessInfo.processInfo.systemUptime
        guard let recording = endRecording() else { return }
        finish(recording, stopUptime: stopUptime, handsFree: false)
    }

    private func finish(_ recording: Capture, stopUptime: Double, handsFree: Bool) {
        let trace = Trace(recording.samples)
        let lips = Trace(lips: recording.lipSamples)
        guard trace != nil || lips != nil else {
            store.removeUncommittedFiles(recording.id)
            if !handsFree {
                message = "Too little AirPods or camera data. Keep your face in view, record for at least half a second, and try again."
            }
            return
        }
        if handsFree, case .practice = recording.prompt {
            // Movement that matches no phrase (talking, yawning) is ignored rather than saved.
            guard model?.predictFused(trace, lips: lips).phraseID != nil else {
                practiceResult = .unsure
                practiceTakeID = nil
                return
            }
        }
        do {
            if recording.prompt.usesMicrophone { try ensureAudioRecorded(at: store.audioURL(recording.id)) }
            var take = makeTake(recording, stopUptime: stopUptime,
                                hz: trace == nil ? 0 : MotionSample.rate(recording.samples) ?? 0)
            if trace != nil { try store.writeMotion(recording.samples, id: take.id) }
            if lips != nil {
                try store.writeLips(recording.lipSamples, id: take.id)
                take.lipSampleCount = recording.lipSamples.count
            }
            try save(take, trace: trace, lips: lips, prompt: recording.prompt)
            if handsFree, case let .pair(phrase, _, _) = recording.prompt { message = "Captured “\(phrase.text)”." }
        } catch {
            store.removeUncommittedFiles(recording.id)
            message = error.localizedDescription
        }
    }

    private func makeTake(_ capture: Capture, stopUptime: Double, hz: Double) -> Take {
        var phrase: Phrase?
        var control: Control?
        var pairIndex: Int?
        var controlIndex: Int?
        var evaluationID: UUID?
        var evaluationIndex: Int?
        let kind: TakeKind
        switch capture.prompt {
        case let .pair(selectedPhrase, slot, pairKind):
            kind = pairKind
            phrase = selectedPhrase
            pairIndex = slot.index
        case let .control(index):
            kind = .trainingControl
            control = Dataset.trainingControls[index]
            controlIndex = index
        case .practice:
            kind = .practice
        case let .evaluation(id, index, trial):
            kind = .evaluation
            phrase = trial.phrase
            control = trial.control
            evaluationID = id
            evaluationIndex = index
        }
        return Take(id: capture.id, kind: kind, phraseID: phrase?.id, label: phrase?.text,
                    pairIndex: pairIndex, control: control, controlIndex: controlIndex,
                    evaluationID: evaluationID, evaluationIndex: evaluationIndex, recordedAt: capture.startedAt,
                    startedAtUptime: capture.startedAtUptime, stoppedAtUptime: stopUptime,
                    audioStartedAtUptime: capture.audioStartedAtUptime, sampleCount: capture.samples.count,
                    observedHz: hz)
    }

    private func save(_ take: Take, trace: Trace?, lips: Trace?, prompt: Prompt) throws {
        var updated = dataset
        switch prompt {
        case let .pair(_, slot, kind):
            if let prior = dataset.take(in: slot, kind: kind), let index = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[index].supersededBy = take.id
            }
        case let .control(index):
            if let prior = dataset.trainingControl(index), let position = updated.takes.firstIndex(where: { $0.id == prior.id }) {
                updated.takes[position].supersededBy = take.id
            }
        case let .evaluation(id, index, _):
            guard let model = evaluationModel, let position = updated.evaluations.firstIndex(where: { $0.id == id }),
                  updated.evaluations[position].results.count == index else {
                throw PrototypeError.message("The evaluation could not find its model and prompt.")
            }
            updated.evaluations[position].results.append(TrialResult(takeID: take.id,
                spoken: model.predict(trace, combined: false), combined: model.predict(trace, combined: true),
                fused: model.fusion == nil ? nil : model.predictFused(trace, lips: lips)))
        case .practice: break
        }
        updated.takes.append(take)
        try commit(updated)

        switch prompt {
        case let .pair(_, slot, kind):
            if kind == .spoken { transcribe(take.id) }
            if dataset.complete(slot) { moveToNextCollection() }
            else { pairKind = .silent }
            adapt()
        case .control:
            moveToNextCollection()
            adapt()
        case .practice:
            handlePractice(take.id, model?.predictFused(trace, lips: lips) ?? .unsure)
        case .evaluation:
            break
        }
    }

    private func transcribe(_ id: UUID) {
        guard whistleReady, !transcribing.contains(id) else { return }
        transcribing.insert(id)
        let audio = store.audioURL(id)
        Task {
            defer { transcribing.remove(id) }
            let result: Result<String, Error>
            if let runtime {
                result = await Task.detached(priority: .userInitiated) { Result { try runtime.transcribe(audio) } }.value
            } else {
                do { result = .success(try await AppleSpeech.transcribe(audio)) } catch { result = .failure(error) }
            }
            guard let index = dataset.takes.firstIndex(where: { $0.id == id }) else { return }
            var updated = dataset
            switch result {
            case let .success(text):
                updated.takes[index].transcript = text
                updated.takes[index].transcriptionError = nil
            case let .failure(error): updated.takes[index].transcriptionError = error.localizedDescription
            }
            do { try commit(updated) }
            catch { message = "Could not save the transcript. \(error.localizedDescription)" }
        }
    }

    func setRecordSpoken(_ on: Bool) {
        guard !isBusy else { return }
        var updated = dataset
        updated.recordSpoken = on ? true : nil
        do { try commit(updated) } catch { message = error.localizedDescription; return }
        moveToNextCollection()
        adapt()
    }

    /// Archives every take and the model so training starts fresh. Files stay on disk.
    func startOver() {
        guard !isBusy else { return }
        var updated = dataset
        for index in updated.takes.indices where updated.takes[index].supersededBy == nil {
            updated.takes[index].supersededBy = Self.archived
        }
        updated.modelID = nil
        do { try commit(updated) } catch { message = error.localizedDescription; return }
        model = nil
        practiceResult = nil
        practiceTakeID = nil
        composed.removeAll()
        section = .collect
        moveToNextCollection()
        message = "Started over. Earlier recordings are archived in Local recordings."
    }

    // MARK: Try it: written output and continual calibration

    var composedText: String { composed.map(\.text).joined(separator: " ") }

    private func handlePractice(_ takeID: UUID, _ result: Prediction) {
        practiceResult = result
        practiceTakeID = takeID
        // Confident results are written out right away; tentative ones wait for a pick.
        guard let phraseID = result.phraseID, result.tentative != true else { return }
        write(result.text, from: takeID)
        // Self-training only when motion and lips independently agree, to avoid reinforcing mistakes.
        if autoAdapt && result.agree == true { label(takeID, phraseID: phraseID, auto: true) }
    }

    /// Accepts the current prediction, or corrects it to another phrase. Either way it becomes training data.
    func confirmPractice(_ phraseID: UUID? = nil) {
        guard let takeID = practiceTakeID, let model,
              let phrase = model.phrases.first(where: { $0.id == (phraseID ?? practiceResult?.phraseID) }) else { return }
        write(phrase.text, from: takeID)
        let corrected = phrase.id != practiceResult?.phraseID
        practiceResult = Prediction(phraseID: phrase.id, text: phrase.text)
        label(takeID, phraseID: phrase.id, auto: false)
        message = corrected ? "Corrected to “\(phrase.text)”. Recalibrating on this take." : "Confirmed. Recalibrating on this take."
    }

    /// Marks the last practice take as not a phrase, so similar movements are rejected from now on.
    func rejectPractice() {
        guard let takeID = practiceTakeID, let index = dataset.takes.firstIndex(where: { $0.id == takeID }) else { return }
        composed.removeAll { $0.takeID == takeID }
        practiceResult = .unsure
        var updated = dataset
        updated.takes[index].confirmedPhraseID = nil
        updated.takes[index].autoConfirmed = nil
        updated.takes[index].rejected = true
        do { try commit(updated) } catch { message = error.localizedDescription; return }
        message = "Saved as not a phrase. Recalibrating."
        adapt()
    }

    func deleteLastWord() {
        guard !composed.isEmpty else { return }
        composed.removeLast()
    }

    func clearComposed() { composed.removeAll() }

    private func write(_ text: String, from takeID: UUID) {
        if let index = composed.lastIndex(where: { $0.takeID == takeID }) {
            composed[index].text = text
        } else {
            composed.append((text, takeID))
        }
    }

    private func label(_ takeID: UUID, phraseID: UUID, auto: Bool) {
        guard let index = dataset.takes.firstIndex(where: { $0.id == takeID }) else { return }
        var updated = dataset
        updated.takes[index].confirmedPhraseID = phraseID
        updated.takes[index].autoConfirmed = auto ? true : nil
        updated.takes[index].rejected = nil
        do { try commit(updated) } catch { message = error.localizedDescription; return }
        adapt()
    }

    /// Retrains in the background without blocking recording, coalescing back-to-back requests.
    private func adapt() {
        guard trainedPhraseCount >= 2, loadingError == nil else { return }
        if isAdapting || isTraining { adaptPending = true; return }
        isAdapting = true
        let snapshot = dataset
        let fileStore = store
        Task {
            defer {
                isAdapting = false
                if adaptPending { adaptPending = false; adapt() }
            }
            do {
                let trained = try await Task.detached(priority: .utility) {
                    let result = try ModelBundle.train(dataset: snapshot, store: fileStore)
                    try fileStore.writeModel(result)
                    return result
                }.value
                var updated = dataset
                updated.modelID = trained.id
                try commit(updated)
                model = trained
            } catch {
                message = "Recalibration failed. \(error.localizedDescription)"
            }
        }
    }

    func train() {
        guard canTrain else { return }
        isTraining = true
        practiceResult = nil
        message = nil
        let snapshot = dataset
        let fileStore = store
        Task {
            defer { isTraining = false }
            do {
                let trained = try await Task.detached(priority: .userInitiated) {
                    let result = try ModelBundle.train(dataset: snapshot, store: fileStore)
                    try fileStore.writeModel(result)
                    return result
                }.value
                var updated = dataset
                updated.modelID = trained.id
                try commit(updated)
                model = trained
                message = "Trained both models on \(trained.phrases.count) phrases."
            } catch {
                message = "Training failed. \(error.localizedDescription)"
            }
        }
    }

    func beginEvaluation() {
        guard !isBusy, activeEvaluation == nil, canEvaluate, let currentModel else { return }
        var trials = dataset.phrases.flatMap { phrase in
            Array(repeating: Trial(phrase: phrase, control: nil), count: 2)
        }
        trials += Dataset.trainingControls.map { Trial(phrase: nil, control: $0) }
        var updated = dataset
        updated.evaluations.append(Evaluation(modelID: currentModel.id, trials: trials.shuffled()))
        do {
            try commit(updated)
            evaluationModel = currentModel
            section = .evaluate
            message = nil
        } catch {
            message = "Could not start evaluation. \(error.localizedDescription)"
        }
    }

    private func commit(_ updated: Dataset) throws {
        try store.save(updated)
        dataset = updated
    }
}
