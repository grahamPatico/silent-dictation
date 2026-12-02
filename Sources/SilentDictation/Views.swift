import AppKit
import SwiftUI

private let mint = Color(red: 0.45, green: 0.90, blue: 0.77)
private let panel = Color.white.opacity(0.055)
private let cardBorder = Color.white.opacity(0.10)

@MainActor
struct WorkspaceView: View {
    @ObservedObject var session: Session
    @AppStorage("showLiveMotionSidebar") private var showLiveMotionSidebar = true
    @State private var editing = false
    @State private var confirmingStartOver = false
    @State private var keyMonitor: Any?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HStack(spacing: 0) {
                sidebar
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if let error = session.loadingError {
                            Label(error, systemImage: "exclamationmark.triangle")
                        } else {
                            switch session.section {
                            case .collect: collection
                            case .practice: practice
                            case .evaluate: evaluation
                            }
                        }
                        if let message = session.message {
                            Text(message).font(.callout).foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(27)
                }
                if showLiveMotionSidebar {
                    Divider()
                    // Scrolls so the taller camera + motion column never pushes the header out of the window.
                    ScrollView {
                        VStack(spacing: 0) {
                            CameraPanel(state: session.camera, session: session.cameraFeed.captureSession) {
                                session.displayLips()
                            }
                            Divider()
                            LiveMotionSidebar(motion: session.motion) { session.displayMotion() }
                        }
                    }
                    .frame(width: 230)
                }
            }
            Divider()
            footer
        }
        .background(Color(red: 0.065, green: 0.085, blue: 0.10))
        .preferredColorScheme(.dark)
        .tint(mint)
        .frame(minWidth: showLiveMotionSidebar ? 935 : 790, minHeight: 575)
        .confirmationDialog("Start training over?", isPresented: $confirmingStartOver) {
            Button("Start over", role: .destructive) { session.startOver() }
        } message: {
            Text("All takes and the model are archived. The recordings stay in Local recordings.")
        }
        .sheet(isPresented: $editing) {
            PhraseEditor(session: session, isPresented: $editing)
        }
        .onAppear {
            session.start()
            if keyMonitor == nil {
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    handleKey(event)
                }
            }
        }
        .onDisappear {
            if let keyMonitor {
                NSEvent.removeMonitor(keyMonitor)
                self.keyMonitor = nil
            }
        }
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard !editing, event.window == NSApp.mainWindow,
              !(event.window?.firstResponder is NSTextView),
              event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return event }
        if event.keyCode == 49 {
            if !event.isARepeat && session.canRecord { session.toggleRecording() }
            return nil
        }
        if event.keyCode == 53 && session.recordingAt != nil {
            session.cancelRecording()
            return nil
        }
        if session.section == .practice && session.recordingAt == nil && session.practiceTakeID != nil {
            // Return accepts, 1–9 corrects to that phrase, X marks "not a phrase", Delete removes the last word.
            if event.keyCode == 36 { session.confirmPractice(); return nil }
            if event.keyCode == 51 { session.deleteLastWord(); return nil }
            let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
            if key == "x" { session.rejectPractice(); return nil }
            if let digit = Int(key), digit >= 1, let phrases = session.model?.phrases, digit <= phrases.count {
                session.confirmPractice(phrases[digit - 1].id)
                return nil
            }
        }
        return event
    }

    private var header: some View {
        HStack(spacing: 13) {
            Image(systemName: "waveform")
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(mint)
                .frame(width: 42, height: 42)
                .background(mint.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Silent Dictation").font(.system(size: 20, weight: .semibold))
                Text("AirPods motion + camera lab").font(.caption).foregroundStyle(.secondary)
                Link("Forked from oliverbhull/silent-dictation by Oliver Hull",
                     destination: URL(string: "https://github.com/oliverbhull/silent-dictation")!)
                    .font(.caption2)
                    .help("Original AirPods motion app by Oliver Hull. This fork adds the camera.")
            }
            Spacer()
            // One pill per sensor. Either one is enough, so a missing sensor is only a warning
            // when the other is missing too.
            VStack(alignment: .trailing, spacing: 5) {
                HStack(spacing: 8) {
                    statusPill(session.camera.rate == nil ? session.camera.title : "Camera · lips tracked",
                               icon: "camera.fill", ok: session.camera.rate != nil,
                               optional: session.motion.rate != nil, help: session.camera.detail)
                    statusPill(session.motion.rate == nil ? "AirPods · not connected" : "AirPods · streaming",
                               icon: "airpodspro", ok: session.motion.rate != nil,
                               optional: session.camera.rate != nil, help: session.motion.detail)
                }
                if session.camera.rate == nil && session.motion.rate == nil {
                    Text("Face the camera or connect AirPods to begin.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Button { session.retryMotion() } label: {
                Image(systemName: "arrow.clockwise")
            }
            .help("Retry AirPods motion")
            .accessibilityLabel("Retry AirPods motion")
            .disabled(session.isBusy)
            Button {
                showLiveMotionSidebar.toggle()
            } label: {
                Image(systemName: "sidebar.right")
                    .foregroundStyle(showLiveMotionSidebar ? mint : Color.primary)
            }
            .help(showLiveMotionSidebar ? "Hide live motion" : "Show live motion")
            .accessibilityLabel(showLiveMotionSidebar ? "Hide live motion" : "Show live motion")
        }
        .padding(.horizontal, 22).padding(.vertical, 15)
    }

    private func statusPill(_ title: String, icon: String, ok: Bool, optional: Bool, help: String) -> some View {
        let color: Color = ok ? mint : optional ? .secondary : .orange
        return Label(ok || !optional ? title : title + " (optional)", systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 9).padding(.vertical, 5)
            .background(color.opacity(0.12), in: Capsule())
            .help(help)
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Section.allCases) { section in
                Button {
                    session.section = section
                } label: {
                    Label(section.rawValue, systemImage: icon(section))
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 9)
                        .background(session.section == section ? mint.opacity(0.13) : .clear,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(session.section == section ? mint : Color.primary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.isBusy)
            }
            Divider().padding(.vertical, 9)
            HStack {
                Text("Phrases").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Edit") { editing = true }
                    .buttonStyle(.link)
                    .disabled(session.isBusy || session.loadingError != nil)
            }
            .padding(.horizontal, 9)
            ScrollView {
            VStack(spacing: 0) {
            ForEach(session.dataset.phrases) { phrase in
                Button {
                    session.section = .collect
                    session.selectPhrase(phrase.id)
                } label: {
                    HStack {
                        Text(phrase.text).lineLimit(1)
                        Spacer(minLength: 5)
                        Text("\(session.dataset.pairCount(for: phrase.id))/\(Dataset.pairGoal)")
                            .monospacedDigit().foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .padding(.horizontal, 9).padding(.vertical, 7)
                    .background(session.section == .collect && session.selectedPair?.phraseID == phrase.id
                                ? panel : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(session.isBusy || session.loadingError != nil)
                .accessibilityLabel("\(phrase.text), \(session.dataset.pairCount(for: phrase.id)) of \(Dataset.pairGoal) rounds")
            }
            }
            }
            Button {
                session.section = .collect
                session.selectControl(session.dataset.nextControl ?? 0)
            } label: {
                HStack {
                    Text("Controls")
                    Spacer()
                    Text("\(session.controlCount)/\(Dataset.trainingControls.count)")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                .font(.callout)
                .padding(.horizontal, 9).padding(.vertical, 7)
                .background(session.section == .collect && session.selectedControl != nil
                            ? panel : .clear, in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(session.isBusy || session.loadingError != nil)
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([session.store.folder])
            } label: {
                Label("Local recordings", systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
            }
            .buttonStyle(.plain)
        }
        .frame(width: 193)
        .padding(15)
    }

    private func icon(_ section: Section) -> String {
        switch section {
        case .collect: return "square.stack"
        case .practice: return "waveform"
        case .evaluate: return "chart.bar.xaxis"
        }
    }

    private var collection: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Teach your phrases").font(.title2.weight(.semibold))
                    Text("Round \(min(session.dataset.completedRounds + 1, Dataset.pairGoal)) of \(Dataset.pairGoal) · \(session.pairedCount) takes · \(session.controlCount) of \(Dataset.trainingControls.count) calibration")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button("Start over", role: .destructive) { confirmingStartOver = true }
                    .disabled(session.isBusy || session.dataset.takes.allSatisfy { $0.supersededBy != nil })
                Button("Undo last take") { session.undoLastTake() }
                    .keyboardShortcut("z", modifiers: .command)
                    .disabled(!session.canUndo)
            }

            guide

            if let prompt = session.prompt {
                VStack(alignment: .leading, spacing: 12) {
                    promptCard(prompt)
                    if let selectedPair = session.selectedPair {
                        pairControls(selectedPair)
                    } else if let selectedControl = session.selectedControl {
                        Picker("Control", selection: Binding(get: { selectedControl }, set: { session.selectControl($0) })) {
                            ForEach(Dataset.trainingControls.indices, id: \.self) { index in
                                Text("\(index + 1). \(Dataset.trainingControls[index].title)").tag(index)
                            }
                        }
                        .disabled(session.isBusy)
                        .frame(maxWidth: 260)
                    }
                }
            } else {
                emptyCard("All rounds done", "The model is trained. Open Write, or select a phrase to redo a take.")
            }

            if session.dataset.spokenPairs, let spoken = session.displayedSpoken {
                transcriptCard(spoken)
            }
        }
    }

    /// Three-step explanation, plus a shortcut to Try it once a model exists.
    private var guide: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 18) {
                step(1, "Mouth the phrase shown", "Silently, once. The camera captures it by itself, or use Space.")
                step(2, "It trains by itself", "The model updates after every take. More rounds, better results.")
                step(3, "Write", "After a round or two, open Write and mouth any phrase.")
            }
            HStack {
                Toggle("Also say each phrase aloud first (research mode)", isOn: Binding(
                    get: { session.dataset.spokenPairs }, set: { session.setRecordSpoken($0) }))
                    .toggleStyle(.checkbox).font(.caption)
                    .disabled(session.isBusy)
                Spacer()
                if let model = session.model {
                    Button("Model ready on \(model.phrases.count) phrases · Write →") { session.section = .practice }
                        .buttonStyle(.borderedProminent)
                        .disabled(session.isBusy)
                } else if session.isAdapting {
                    Label("Training…", systemImage: "bolt").font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("A model appears after 2 phrases have a take.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .card()
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text("\(number)").font(.caption.weight(.bold)).foregroundStyle(Color.black)
                .frame(width: 20, height: 20).background(mint, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func pairControls(_ slot: PairSlot) -> some View {
        HStack(spacing: 9) {
            Picker("Round", selection: Binding(get: { slot.index }, set: {
                session.selectPair(PairSlot(phraseID: slot.phraseID, index: $0))
            })) {
                ForEach(1...Dataset.pairGoal, id: \.self) { index in
                    let complete = session.dataset.complete(PairSlot(phraseID: slot.phraseID, index: index))
                    Text(complete ? "\(index) ✓" : "\(index)").tag(index)
                }
            }
            .frame(maxWidth: 116)
            Spacer()
            if session.dataset.spokenPairs {
                Button("Redo spoken") { session.armRedo(.spoken) }
                    .keyboardShortcut("1", modifiers: [.command, .shift])
                    .disabled(session.dataset.take(in: slot, kind: .spoken) == nil)
            }
            Button("Redo this take") { session.armRedo(.silent) }
                .keyboardShortcut("2", modifiers: [.command, .shift])
                .disabled(session.dataset.take(in: slot, kind: .silent) == nil)
        }
        .disabled(session.isBusy)
    }

    private func transcriptCard(_ take: Take) -> some View {
        let transcript = take.transcript
        let normalized: (String) -> [String] = { value in
            value.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let mismatch = transcript.map { normalized($0) != normalized(take.label ?? "") } ?? false
        return VStack(alignment: .leading, spacing: 6) {
            Text("Transcript").font(.subheadline.weight(.semibold))
            Text(take.transcriptionError ?? transcript.flatMap { $0.isEmpty ? nil : $0 }
                 ?? (transcript == "" ? "No speech recognized"
                     : session.whistleReady ? "Transcribing on-device…" : "Transcripts off. Recording still works."))
                .font(.callout)
                .foregroundStyle(mismatch || take.transcriptionError != nil ? Color.orange : Color.primary)
                .textSelection(.enabled)
            Text(mismatch ? "Check this take · Expected “\(take.label ?? "")”" : "Spoken label · \(take.label ?? "")")
                .font(.caption).foregroundStyle(.secondary)
        }
        .card()
    }

    private func promptCard(_ prompt: Prompt) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(prompt.modeTitle, systemImage: prompt.usesMicrophone ? "mic" : "waveform.path")
                    .font(.caption.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(mint)
                Spacer()
                if session.recordingAt != nil || session.mouthActive {
                    Label(session.recordingAt != nil ? "Recording" : "Capturing", systemImage: "record.circle")
                        .font(.caption.weight(.semibold)).foregroundStyle(.red)
                } else if let slot = session.selectedPair, session.section == .collect {
                    Text("ROUND \(slot.index) OF \(Dataset.pairGoal)")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Text(prompt.title)
                .font(.system(size: 40, weight: .semibold, design: .default))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(session.handsFreeActive
                 ? "Hands-free: mouth it once. It is captured when your mouth stops moving."
                 : prompt.instruction)
                .font(.callout).foregroundStyle(.secondary)
            if session.motion.rate == nil && session.camera.rate == nil {
                Text("Recording opens when AirPods motion is streaming or the camera sees your face.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .card(padding: 20)
    }

    private var practice: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Silently write").font(.title2.weight(.semibold))
            if let prompt = session.prompt {
                composedCard
                promptCard(prompt)
                if let result = session.practiceResult {
                    resultCard(result)
                }
                if let model = session.model {
                    calibrationCard(model)
                }
            } else {
emptyCard("Teach a few phrases first", "Open Teach and record at least two phrases. The model trains by itself.")
            }
        }
    }

    private var composedCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Text").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(session.composedText, forType: .string)
                }
                .disabled(session.composed.isEmpty)
                Button("Clear") { session.clearComposed() }.disabled(session.composed.isEmpty)
            }
            Text(session.composed.isEmpty ? "Recognized phrases appear here." : session.composedText)
                .font(.title3)
                .foregroundStyle(session.composed.isEmpty ? Color.secondary : Color.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        }
        .card()
    }

    private func resultCard(_ result: Prediction) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(result.phraseID == nil ? "Movement seen, but no phrase matched" : result.tentative == true ? "Best guess · pick to write it" : "Written")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            Text(result.text).font(.title.weight(.semibold))
                .foregroundStyle(result.phraseID == nil || result.tentative == true ? Color.orange : mint)
            if let alternative = result.alternative {
                Text("Also possible · \(alternative)").font(.callout).foregroundStyle(.secondary)
            }
            if result.motionText != nil || result.lipText != nil {
                Text("AirPods · \(result.motionText ?? "none")    Lips · \(result.lipText ?? "no face")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if session.practiceTakeID != nil, let phrases = session.model?.phrases {
                Text("Correct it (keys 1–9), Return to accept, X if you weren’t mouthing a phrase.")
                    .font(.caption).foregroundStyle(.secondary)
                PhraseChips(phrases: phrases, selected: result.phraseID) { session.confirmPractice($0.id) }
                HStack {
                    Button("Accept") { session.confirmPractice() }
                        .disabled(result.phraseID == nil)
                    Button("Not a phrase") { session.rejectPractice() }
                }
            }
        }
        .card()
    }

    private func calibrationCard(_ model: ModelBundle) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Continual calibration").font(.subheadline.weight(.semibold))
                Spacer()
                if session.isAdapting { ProgressView().controlSize(.small) }
                Toggle("Learn from confident takes", isOn: $session.autoAdapt)
                    .toggleStyle(.switch).controlSize(.small)
                    .help("Adds takes where AirPods and lips agree confidently. Corrections are always learned.")
            }
            if let fusion = model.fusion {
                Text("Sensor weight from self-test · "
                     + (fusion.motionAccuracy.map { String(format: "AirPods %.0f%% accurate", $0 * 100) }
                        ?? "AirPods need takes recorded with motion")
                     + (fusion.lipAccuracy.map { String(format: " · Lips %.0f%% accurate", $0 * 100) }
                        ?? " · Lips need takes recorded with the camera"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Text(model.phrases.map { "\($0.text) +\(session.dataset.adaptationCount(for: $0.id))" }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Text("Each phrase keeps its \(Dataset.adaptationWindow) most recent confirmed takes, so the model follows changes in fit, lighting, and posture.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .card()
    }

    private var evaluation: some View {
        VStack(alignment: .leading, spacing: 17) {
            Text("Evaluate on fresh takes").font(.title2.weight(.semibold))
            if let evaluation = session.activeEvaluation {
                if let prompt = session.prompt {
                    Text("Trial \(evaluation.results.count + 1) of \(evaluation.trials.count)")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    ProgressView(value: Double(evaluation.results.count), total: Double(evaluation.trials.count))
                        .accessibilityLabel("Evaluation progress")
                    promptCard(prompt)
                    Text("Predictions appear after the round.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    emptyCard("Evaluation model unavailable", "The saved model file for this round could not be opened.")
                }
            } else {
                if let evaluation = session.latestEvaluation, evaluation.finished {
                    EvaluationReport(evaluation: evaluation)
                } else {
                    emptyCard("Spoken only vs. spoken + silent",
                              "Record two fresh silent takes per phrase and four motion controls in shuffled order. Both models use the same test recordings.")
                }
                Button(session.latestEvaluation == nil ? "Start shuffled round" : "Start another round") {
                    session.beginEvaluation()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!session.canEvaluate || session.isBusy)
                if !session.canEvaluate {
                    Text("Finish at least one pair for every phrase and train to unlock evaluation.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func emptyCard(_ title: String, _ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
        .card()
    }

    private var footer: some View {
        HStack(spacing: 13) {
            Button {
                session.toggleRecording()
            } label: {
                HStack(spacing: 9) {
                    Text("Space")
                        .font(.system(.caption, design: .monospaced).weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(.black.opacity(0.13), in: RoundedRectangle(cornerRadius: 4))
                    Text(session.recordingAt == nil ? "Start recording" : "Stop recording")
                        .fontWeight(.semibold)
                }
                .padding(4)
            }
            .buttonStyle(.borderedProminent)
            .tint(session.recordingAt == nil ? mint : .red)
            .foregroundStyle(Color.black)
            .disabled(!session.canRecord)
            .accessibilityLabel(session.recordingAt == nil ? "Start recording (Space)" : "Stop recording (Space)")

            if let started = session.recordingAt {
                TimelineView(.periodic(from: started, by: 0.1)) { tick in
                    Text(String(format: "%.1f s", max(0, tick.date.timeIntervalSince(started))))
                        .monospacedDigit().font(.callout).foregroundStyle(.red)
                }
                Text("Esc cancels").font(.caption).foregroundStyle(.secondary)
            } else if session.isRequestingMic {
                Text("Waiting for microphone access…").font(.caption).foregroundStyle(.secondary)
            } else if session.handsFreeActive {
                Label(session.mouthActive ? "Capturing…" : "Hands-free · just mouth the phrase",
                      systemImage: session.mouthActive ? "record.circle" : "mouth")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(session.mouthActive ? Color.red : mint)
            } else if session.dataset.spokenPairs {
                Text(session.whistleStatus)
                    .font(.caption).foregroundStyle(session.whistleReady ? Color.secondary : .orange)
                    .lineLimit(2)
                    .help(session.whistleStatus)
            } else {
                Text("Space starts and stops a take").font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle("Hands-free", isOn: $session.handsFree)
                .toggleStyle(.switch).controlSize(.small)
                .help("Capture a phrase automatically when the camera sees your mouth move, then stop. Space still works.")
            Button {
                session.train()
            } label: {
                Label(session.isTraining ? "Training…" : "Retrain", systemImage: "bolt")
                    .padding(4)
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])
            .disabled(!session.canTrain)
            .help("Train both motion models from the saved pairs and controls")
        }
        .padding(.horizontal, 22).padding(.vertical, 12)
    }
}

@MainActor
private struct PhraseEditor: View {
    let session: Session
    @Binding var isPresented: Bool
    @State private var phrases: [String] = []
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Edit vocabulary").font(.title2.weight(.semibold))
            Text("Use \(Dataset.phraseLimit.lowerBound)–\(Dataset.phraseLimit.upperBound) words or short phrases. Changing one starts its collection from pair one. Earlier takes stay in the local archive.")
                .font(.callout).foregroundStyle(.secondary)
            ScrollView {
                VStack(spacing: 7) {
                    ForEach(phrases.indices, id: \.self) { index in
                        HStack {
                            TextField("Phrase \(index + 1)", text: $phrases[index])
                            Button { phrases.remove(at: index) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless)
                                .disabled(phrases.count <= Dataset.phraseLimit.lowerBound)
                                .accessibilityLabel("Remove phrase \(index + 1)")
                        }
                    }
                }
            }
            .frame(maxHeight: 360)
            Button("Add phrase") { phrases.append("") }
                .disabled(phrases.count >= Dataset.phraseLimit.upperBound)
            if let error { Text(error).font(.callout).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button("Save phrases") {
                    do {
                        try session.savePhrases(phrases)
                        isPresented = false
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 440)
        .onAppear { phrases = session.dataset.phrases.map(\.text) }
    }
}

private struct EvaluationReport: View {
    let evaluation: Evaluation

    private struct Score {
        var phraseTotal = 0
        var phraseCorrect = 0
        var controlTotal = 0
        var controlRejected = 0
        var confusions: [String: Int] = [:]
    }

    private func score(_ prediction: (TrialResult) -> Prediction) -> Score {
        var tally = Score()
        for (trial, result) in zip(evaluation.trials, evaluation.results) {
            let guess = prediction(result)
            if let phrase = trial.phrase {
                tally.phraseTotal += 1
                if guess.phraseID == phrase.id {
                    tally.phraseCorrect += 1
                } else {
                    tally.confusions["\(phrase.text) → \(guess.text)", default: 0] += 1
                }
            } else {
                tally.controlTotal += 1
                if guess.phraseID == nil {
                    tally.controlRejected += 1
                } else {
                    tally.confusions["\(trial.title) → \(guess.text)", default: 0] += 1
                }
            }
        }
        return tally
    }

    var body: some View {
        let spoken = score(\.spoken)
        let combined = score(\.combined)
        let hasFused = evaluation.results.allSatisfy { $0.fused != nil }
        let fused = score { $0.fused ?? .unsure }
        let delta = combined.phraseCorrect - spoken.phraseCorrect
        VStack(alignment: .leading, spacing: 13) {
            HStack(alignment: .top, spacing: 12) {
                column("Spoken only", score: spoken)
                column("Spoken + silent", score: combined)
                if hasFused { column("+ camera", score: fused) }
            }
            Text(delta == 0 ? "Both models got the same number of phrases right."
                 : "Adding silent takes got \(abs(delta)) \(delta > 0 ? "more" : "fewer") \(abs(delta) == 1 ? "phrase" : "phrases") right.")
                .font(.callout)
            DisclosureGroup("All \(evaluation.trials.count) trial results") {
                ForEach(evaluation.trials.indices, id: \.self) { index in
                    let trial = evaluation.trials[index]
                    let result = evaluation.results[index]
                    VStack(alignment: .leading, spacing: 3) {
                        Text(trial.title).fontWeight(.medium)
                        Text("Spoken  \(result.spoken.displayText)    ·    With silent  \(result.combined.displayText)"
                             + (result.fused.map { "    ·    + camera  \($0.displayText)" } ?? ""))
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }
            .font(.callout)
        }
    }

    private func column(_ title: String, score: Score) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.semibold))
            Text("\(score.phraseCorrect)/\(score.phraseTotal)").font(.system(size: 33, weight: .semibold)).foregroundStyle(mint)
            Text("Phrases correct").font(.caption).foregroundStyle(.secondary)
            Text("\(score.controlRejected)/\(score.controlTotal) controls rejected").font(.callout)
            Divider()
            if score.confusions.isEmpty {
                Text("No confusions").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(score.confusions.keys.sorted(), id: \.self) { confusion in
                Text("\(confusion) · \(score.confusions[confusion, default: 0])").font(.caption)
            }
        }
        .card(padding: 13)
    }
}

private extension View {
    func card(padding: CGFloat = 15) -> some View {
        self.padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(panel, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(cardBorder).allowsHitTesting(false))
    }
}

/// Wrapping grid of tappable phrase chips, numbered for the 1–9 shortcuts.
private struct PhraseChips: View {
    let phrases: [Phrase]
    let selected: UUID?
    let action: (Phrase) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 130), spacing: 7)], alignment: .leading, spacing: 7) {
            ForEach(phrases.indices, id: \.self) { index in
                let phrase = phrases[index]
                Button { action(phrase) } label: {
                    Text(index < 9 ? "\(index + 1)  \(phrase.text)" : phrase.text).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.bordered)
                .tint(phrase.id == selected ? mint : nil)
            }
        }
    }
}
