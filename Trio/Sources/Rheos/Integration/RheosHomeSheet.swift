import AVFoundation
import PhotosUI
import Speech
import SwiftUI
import Swinject
import UIKit

struct RheosHomeSheet: View {
    let resolver: Resolver
    @Environment(\.dismiss) private var dismiss
    @State private var question = ""
    @State private var answer = ""
    @State private var cardToken = 0
    @State private var showCamera = false
    @State private var cameraJPEG: Data?

    var body: some View {
        NavigationStack {
            Form {
                Section("Modus") {
                    // The status that used to sit on the home screen. Switching to Scharf keeps its
                    // preview and confirmation in Settings → Rheos.
                    RheosModeBanner()
                    RheosRecoveryRow(resolver: resolver)
                    if RheosModeStore.current != .scharf {
                        Text("Scharf wird in Einstellungen → Rheos eingeschaltet, mit Vorschau und Bestätigung.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                RheosPromptList(resolver: resolver)
                Section("Rheos Pilot (Schatten)") {
                    // An own dosing rule, replayed on the stored loops. It doses nothing.
                    let lines = RheosPilot.load()?.lines ?? ["Der Pilot-Bericht entsteht bei der nächsten Rheos-Auswertung."]
                    ForEach(lines, id: \.self) { line in
                        Text(line).font(.footnote)
                    }
                }
                Section("Chat") {
                    TextField("Frage", text: $question)
                    HStack {
                        RheosMicButton { question = $0 }
                        Button("Antwort") {
                            Task { await ask() }
                        }
                    }
                    .buttonStyle(.borderless)
                    if !answer.isEmpty {
                        Text(answer).font(.footnote)
                    }
                    RheosActionCards(resolver: resolver, token: cardToken)
                }
                RheosMealForm(
                    resolver: resolver,
                    nestedInHomeSheet: true,
                    showCamera: $showCamera,
                    cameraJPEG: $cameraJPEG,
                    dismissHome: { dismiss() }
                )
            }
            .navigationTitle("Rheos")
            .toolbar {
                Button("Schließen") { dismiss() }
            }
        }
        // Presented from the stable NavigationStack, not from the lazy Form row. The picker
        // only reports; closing it is this binding alone, so it is dismissed once.
        .fullScreenCover(isPresented: $showCamera) {
            RheosCameraPicker(
                onImage: { data in cameraJPEG = data },
                onClose: { showCamera = false }
            )
        }
    }

    private func ask() async {
        let dataset = RheosStore.shared.loadDataset()
        let state = RheosStore.shared.loadDocument()
        let report = RheosReportBuilder.build(
            dataset: dataset,
            mode: RheosModeStore.current,
            bounds: state.bounds,
            previous: state.applied,
            autosensMin: 0.7,
            autosensMax: 1.2,
            targets: RheosTargetLoader.schedule(resolver: resolver),
            now: Date()
        )
        let result = await RheosChatEngine.reply(
            question: question,
            report: report,
            resolver: resolver,
            settingsNote: RheosTrioSettingsReader.note(resolver: resolver) + "\n" + (RheosStore.shared.loadDocument().activity?.line ?? "")
        )
        answer = "\(result.text)\n\nQuelle: \(result.source)"
        // A wish like „ich bin heute krank“ becomes a card; it runs only on „Bestätigen“.
        _ = await resolver.resolve(RheosCoordinator.self)?.proposeChatActions(
            question: question,
            modelKinds: result.suggestions.map(\.kind)
        )
        cardToken += 1
    }
}

struct RheosMealForm: View {
    let resolver: Resolver
    var nestedInHomeSheet = false
    var showCamera: Binding<Bool> = .constant(false)
    var cameraJPEG: Binding<Data?> = .constant(Optional<Data>.none)
    var dismissHome: () -> Void = {}
    @State private var note = ""
    @State private var carbs = ""
    @State private var fat = ""
    @State private var protein = ""
    @State private var status = ""
    @State private var photo: PhotosPickerItem?
    @State private var kind: RheosMealKind?
    @State private var aiCarbs: Double?
    /// Fields the person typed into since the running estimate started.
    @State private var edited: Set<RheosMealField> = []
    /// Only one estimate at a time; a newer one cancels this and the older result is ignored.
    @State private var estimateTask: Task<Void, Never>?
    @State private var estimateID = UUID()

    var body: some View {
        Section("Mahlzeit") {
            // Quick kinds: grams learned from the meals saved with that kind.
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(RheosMealKind.quick) { quick in
                        Button(quick.title) { choose(quick) }
                            .buttonStyle(.bordered)
                            .tint(kind == quick ? Color.accentColor : Color.secondary)
                    }
                }
            }
            TextField("Beschreibung", text: $note)
            TextField("Kohlenhydrate g", text: tracked($carbs, .carbs))
            TextField("Fett g", text: tracked($fat, .fat))
            TextField("Protein g", text: tracked($protein, .protein))
            HStack {
                PhotosPicker(selection: $photo, matching: .images) { Text("Mediathek") }
                Button("Kamera") {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        showCamera.wrappedValue = true
                    } else {
                        status = "Keine Kamera auf diesem Gerät. Bitte die Mediathek oder Gramm verwenden."
                    }
                }
                RheosMicButton(onText: { note = $0 }, onFailure: { status = $0 })
            }
            // Borderless, so a tap in this row hits only the button under the finger.
            .buttonStyle(.borderless)
            Button("Schätzen") { startEstimate(.text(note)) }
            Button("In den Kohlenhydrat-Bildschirm") { stage() }
            if !status.isEmpty { Text(status).font(.footnote) }
        }
        .onChange(of: photo) { _, item in
            guard let item else { return }
            photo = nil
            Task {
                let data: Data?
                do { data = try await item.loadTransferable(type: Data.self) } catch { data = nil }
                guard let data else {
                    status = "Das Foto konnte nicht gelesen werden."
                    return
                }
                startEstimate(.photo(data))
            }
        }
        .onChange(of: cameraJPEG.wrappedValue) { _, data in
            guard let data else { return }
            cameraJPEG.wrappedValue = nil
            startEstimate(.photo(data))
        }
    }

    /// A binding that marks the field as typed by the person. Filling it from code does not.
    private func tracked(_ value: Binding<String>, _ field: RheosMealField) -> Binding<String> {
        Binding(
            get: { value.wrappedValue },
            set: { newValue in
                if newValue != value.wrappedValue { edited.insert(field) }
                value.wrappedValue = newValue
            }
        )
    }

    /// Shows the learned grams at once, then refines them with the remote/Apple estimate.
    /// It only fills fields; nothing here gives or offers a bolus.
    private func startEstimate(_ request: RheosMealRequest) {
        if case let .text(text) = request, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            status = "Bitte eine Beschreibung oder Gramm eintragen."
            return
        }
        estimateTask?.cancel()
        let id = UUID()
        estimateID = id
        edited = []
        let instant = RheosMealInstant.estimate(kind: kind)
        fill(instant.meal, emptyOnly: true)
        status = RheosMealInstant.status(kind: instant.kind, count: instant.count)
        estimateTask = Task {
            let result: (RheosMealEstimate?, String)
            switch request {
            case let .text(text):
                result = await RheosMealAssist.estimate(description: text, resolver: resolver)
            case let .photo(data):
                result = await RheosMealAssist.estimate(jpeg: data, resolver: resolver)
            }
            guard !Task.isCancelled, estimateID == id else { return }
            estimateTask = nil
            show(result)
        }
    }

    private func cancelEstimate() {
        estimateTask?.cancel()
        estimateTask = nil
        estimateID = UUID()
    }

    private func show(_ result: (RheosMealEstimate?, String)) {
        if var meal = result.0 {
            kind = .ai
            aiCarbs = meal.carbs
            var adjusted = ""
            // How this person usually corrects the AI's carbs, from their own saved meals.
            if let learned = RheosMealKindLearning.aiFactor(entries: RheosMealKindLearning.load()), abs(learned.factor - 1) >= 0.05 {
                meal.carbs = (meal.carbs * learned.factor).rounded()
                adjusted = String(format: " An dich angepasst ×%.2f (aus %d Mahlzeiten).", learned.factor, learned.count)
            }
            let kept = !edited.isEmpty ? " Deine Eingaben sind geblieben." : ""
            fill(meal, emptyOnly: false)
            status = "Quelle: \(result.1).\(adjusted)\(kept) Tippe auf den Kohlenhydrat-Bildschirm, du speicherst dort."
        } else if !result.1.isEmpty {
            status = result.1 + " Die Sofort-Schätzung bleibt stehen, bitte prüfen."
        }
    }

    private func choose(_ quick: RheosMealKind) {
        // A kind picked by hand wins over an estimate that is still running.
        cancelEstimate()
        edited = []
        kind = quick
        aiCarbs = nil
        let learned = RheosMealKindLearning.suggestion(for: quick, entries: RheosMealKindLearning.load())
        carbs = String(format: "%.0f", learned.carbs)
        fat = String(format: "%.0f", learned.fat)
        protein = String(format: "%.0f", learned.protein)
        if note.isEmpty { note = quick.title }
        status = learned.count >= RheosMealKindLearning.minimumEntries
            ? "\(quick.title): gelernt aus \(learned.count) deiner Mahlzeiten. Anpassen, dann zum Kohlenhydrat-Bildschirm."
            : "\(quick.title): Startwert. Ab \(RheosMealKindLearning.minimumEntries) gespeicherten Mahlzeiten lernt Rheos deine Menge."
    }

    /// Writes the grams into fields the person has not typed into meanwhile.
    /// `emptyOnly` also keeps every field that already holds a value (for the instant estimate).
    private func fill(_ meal: RheosMealEstimate, emptyOnly: Bool) {
        let typed = edited
        func merged(_ current: String, _ value: Double, _ field: RheosMealField) -> String {
            if typed.contains(field) { return current }
            if emptyOnly, !current.trimmingCharacters(in: .whitespaces).isEmpty { return current }
            return String(format: "%.0f", value)
        }
        carbs = merged(carbs, meal.carbs, .carbs)
        fat = merged(fat, meal.fat, .fat)
        protein = merged(protein, meal.protein, .protein)
    }

    private func stage() {
        cancelEstimate()
        let draft = RheosMealEstimate(
            carbs: Double(carbs.replacingOccurrences(of: ",", with: ".")) ?? 0,
            fat: Double(fat.replacingOccurrences(of: ",", with: ".")) ?? 0,
            protein: Double(protein.replacingOccurrences(of: ",", with: ".")) ?? 0,
            kcal: nil,
            note: note
        )
        if let problem = RheosMealHandoff.saveForTreatments(draft) {
            status = problem
            return
        }
        if let kind {
            RheosMealKindLearning.append(RheosMealKindEntry(
                date: Date(),
                kind: kind,
                carbs: draft.carbs,
                fat: draft.fat,
                protein: draft.protein,
                aiCarbs: kind == .ai ? aiCarbs : nil
            ))
        }
        status = "Werte sind bereit. Der Kohlenhydrat-Bildschirm öffnet sich. Du speicherst dort."
        if nestedInHomeSheet {
            RheosMealHandoff.requestOpenAfterDismiss()
            dismissHome()
        } else {
            resolver.resolve(Router.self)?.mainModalScreen.send(.treatmentView)
            debug(.default, "Rheos opened Treatments from the current sheet")
        }
    }
}

struct RheosMicButton: View {
    var onText: (String) -> Void
    var onFailure: (String) -> Void = { _ in }
    @State private var listening = false
    @State private var session = RheosSpeechSession()

    var body: some View {
        Button(listening ? "Stopp" : "Mikrofon") {
            if listening {
                session.stop()
                listening = false
            } else {
                start()
            }
        }
        // Leaving the screen ends dictation, so the microphone and audio session do not stay on.
        .onDisappear {
            session.stop()
            listening = false
        }
    }

    private func start() {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                Task { @MainActor in
                    onFailure("Spracherkennung ist nicht erlaubt. Bitte in den Einstellungen erlauben oder tippen.")
                }
                return
            }
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                guard granted else {
                    Task { @MainActor in
                        onFailure("Das Mikrofon ist nicht erlaubt. Bitte in den Einstellungen erlauben oder tippen.")
                    }
                    return
                }
                Task { @MainActor in
                    let started = session.begin(onText: onText)
                    listening = started
                    if !started {
                        onFailure("Die Spracherkennung konnte nicht starten. Bitte tippen.")
                    }
                }
            }
        }
    }
}

/// Owns the audio engine so the tap closure does not capture the SwiftUI view.
/// The tap block is `@Sendable` in current SDKs; this box is the only capture.
final class RheosSpeechSession: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var tapInstalled = false
    private var onText: ((String) -> Void)?

    func begin(onText: @escaping (String) -> Void) -> Bool {
        lock.lock()
        self.onText = onText
        lock.unlock()
        let audio = AVAudioSession.sharedInstance()
        do {
            try audio.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker])
            try audio.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            return false
        }
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de-DE")) ?? SFSpeechRecognizer()
        guard let recognizer, recognizer.isAvailable else { return false }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        lock.lock()
        self.request = request
        lock.unlock()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            lock.lock()
            self.request = nil
            lock.unlock()
            return false
        }
        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            self?.append(buffer)
        }
        tapInstalled = true
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            tapInstalled = false
            return false
        }
        let recognition = recognizer.recognitionTask(with: request) { [weak self] result, _ in
            guard let text = result?.bestTranscription.formattedString else { return }
            self?.deliver(text)
        }
        lock.lock()
        task = recognition
        lock.unlock()
        return true
    }

    func stop() {
        engine.stop()
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        lock.lock()
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        lock.unlock()
    }

    private func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        request?.append(buffer)
        lock.unlock()
    }

    private func deliver(_ text: String) {
        lock.lock()
        let callback = onText
        lock.unlock()
        DispatchQueue.main.async {
            callback?(text)
        }
    }
}

/// The picker reports the photo and asks to close; the presenting view owns the
/// `isPresented` binding, so there is exactly one dismissal (no extra `dismiss()`).
struct RheosCameraPicker: UIViewControllerRepresentable {
    var onImage: (Data) -> Void
    var onClose: () -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = UIImagePickerController.isSourceTypeAvailable(.camera) ? .camera : .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_: UIImagePickerController, context: Context) {
        context.coordinator.parent = self
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        var parent: RheosCameraPicker
        private var closed = false
        init(parent: RheosCameraPicker) { self.parent = parent }

        func imagePickerController(
            _: UIImagePickerController,
            didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
        ) {
            let data = (info[.originalImage] as? UIImage)?.jpegData(compressionQuality: 0.8)
            close(with: data)
        }

        func imagePickerControllerDidCancel(_: UIImagePickerController) {
            close(with: nil)
        }

        /// Runs once, whichever delegate call comes first.
        private func close(with data: Data?) {
            guard !closed else { return }
            closed = true
            if let data { parent.onImage(data) }
            parent.onClose()
        }
    }
}

struct RheosPromptList: View {
    let resolver: Resolver
    @State private var speech = ""

    var body: some View {
        let state = RheosStore.shared.loadDocument()
        let dataset = state.dataset
        let sport = RheosSportLearning.learn(
            workouts: dataset.workouts,
            glucose: dataset.glucose,
            now: Date(),
            calendar: .current
        )
        let night = RheosNightReview.check(glucose: dataset.glucose, now: Date(), calendar: .current)
        let lines = RheosPromptLines.lines(openUAM: state.openUAM, sport: sport, night: night)
        if !lines.isEmpty || state.openUAM != nil {
            Section("Rückfrage") {
                if let sportText = sport.suggestion {
                    Text(sportText).font(.footnote)
                } else if !sport.summary.isEmpty {
                    Text(sport.summary).font(.footnote)
                }
                if night.shouldShowBeforeBasal {
                    Text(night.summary).font(.footnote)
                }
                ForEach(lines) { line in
                    Button(line.title) {
                        Task {
                            let confirmed = await resolver.resolve(RheosCoordinator.self)?.confirmKind(
                                kind: line.kind,
                                note: line.note,
                                suggestionID: line.id,
                                startPreset: true
                            )
                            speech = confirmed ?? ""
                        }
                    }
                }
                if state.openUAM != nil {
                    TextField("Frei sprechen oder tippen", text: $speech)
                    RheosMicButton { speech = $0 }
                    Button("Antwort zur Rückfrage") {
                        let kind = RheosUAM.interpret(speech)
                        Task {
                            let confirmed = await resolver.resolve(RheosCoordinator.self)?.confirmKind(
                                kind: kind.rawValue,
                                note: speech,
                                startPreset: false
                            )
                            speech = confirmed ?? ""
                        }
                    }
                }
            }
        }
    }
}

struct RheosBolusHint: View {
    var trioPercent: Double
    var smbOn: Bool
    var uamOn: Bool
    var maxIOB: Double
    var calculatorUnits: Double
    var onFill: (Double) -> Void
    @State private var confirmed = false

    var body: some View {
        let dataset = RheosStore.shared.loadDataset()
        let bands = RheosAbsorption.bands(
            RheosAbsorption.points(
                meals: dataset.meals,
                glucose: dataset.glucose,
                late: RheosStore.shared.loadDocument().lateDigestion,
                calendar: .current
            )
        )
        let share = RheosBolusShare.suggest(
            hour: Calendar.current.component(.hour, from: Date()),
            trioPercent: trioPercent,
            bands: bands,
            calculatorUnits: calculatorUnits,
            smbOn: smbOn,
            uamOn: uamOn,
            maxIOB: maxIOB,
            modeIsScharf: RheosModeStore.current == .scharf
        )
        VStack(alignment: .leading, spacing: 4) {
            Text(share.line)
                .font(.footnote)
            if share.copiesIntoField, confirmed {
                Button("Rheos-Anteil ins Bolusfeld") { onFill(share.immediateUnits) }
                    .font(.footnote)
            } else if share.copiesIntoField {
                Button("Sofort-Anteil bestätigen") {
                    var state = RheosStore.shared.loadDocument()
                    state.absorptionShareConfirmed = true
                    RheosStore.shared.saveDocument(state)
                    confirmed = true
                }
                .font(.footnote)
            }
        }
        .onAppear {
            confirmed = RheosStore.shared.loadDocument().absorptionShareConfirmed
        }
    }
}

enum RheosTeamPDF {
    static func write(_ text: String) -> URL? {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 595, height: 842))
        let data = renderer.pdfData { context in
            context.beginPage()
            let body = NSAttributedString(
                string: "Rheos Bericht für das Diabetesteam\n\n\(text)\n\nKeine Dosierungsanweisung.",
                attributes: [.font: UIFont.systemFont(ofSize: 12)]
            )
            body.draw(in: CGRect(x: 36, y: 36, width: 523, height: 770))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rheos-bericht.pdf")
        do {
            try data.write(to: url)
            return url
        } catch {
            return nil
        }
    }
}

/// Today's recovery from Health and what Rheos learned about its effect on insulin need.
struct RheosRecoveryRow: View {
    let resolver: Resolver
    @State private var headline = ""
    @State private var detail = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(headline.isEmpty ? "Erholung wird berechnet…" : headline)
                .font(.footnote)
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            let basal = RheosChatEngine.scheduledBasal(resolver: resolver)
            let accepted = RheosStore.shared.loadDocument().acceptedSignals.contains(RheosRecovery.signalName)
            let result = await Task.detached(priority: .utility) { () -> (String, String) in
                let status = RheosRecovery.status(
                    dataset: RheosStore.shared.loadDataset(),
                    scheduledBasal: basal,
                    accepted: accepted,
                    now: Date(),
                    calendar: .current
                )
                return (status.headline, status.detail)
            }.value
            headline = result.0
            detail = result.1
        }
    }
}
