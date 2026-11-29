import PhotosUI
import SwiftUI
import Swinject
import UIKit

struct RheosSuggestionsView: View {
    let resolver: Resolver

    @Environment(\.colorScheme) private var colorScheme
    @Environment(AppState.self) private var appState

    @State private var report: RheosReport?
    @State private var status = ""
    @State private var question = ""
    @State private var answer = ""
    @State private var comparison = ""
    @State private var mealCarbs = ""
    @State private var mealFat = ""
    @State private var mealProtein = ""
    @State private var mealNote = ""
    @State private var photo: PhotosPickerItem?
    @State private var showCamera = false
    /// Meal fields the person typed into since the running estimate started.
    @State private var mealEdited: Set<RheosMealField> = []
    /// Only one meal estimate at a time; a newer one cancels this and the older result is ignored.
    @State private var estimateTask: Task<Void, Never>?
    @State private var estimateID = UUID()
    @State private var suggestions: [RheosChatSuggestion] = []
    @State private var cardToken = 0
    @State private var siteName = ""
    @State private var care = RheosCareReport(
        patchCheck: nil,
        compressionExcluded: [],
        siteNotes: [],
        weekly: "",
        hypoSuggestion: nil,
        alcohol: nil
    )
    @State private var showWeeklyShare = false
    @State private var weeklyURL: URL?

    var body: some View {
        Form {
            Section {
                Text("Nur Vorschlag, keine Wirkung. Diese Seite dosiert nicht und schickt keinen Bolus.")
                    .font(.footnote)
                if RheosModeStore.current == .scharf {
                    Text("Scharf kann ISF, KH-Faktor und Basal über den Profil-Haken anpassen. SMB und UAM bleiben Trios Algorithmus.")
                        .font(.footnote)
                }
                if let report, let notice = RheosNightLow.notice(RheosNightLow.hours(from: report.hourly)) {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            mealSection

            RheosPromptList(resolver: resolver)

            if let report {
                Section("Stabilität") {
                    Text(report.stability.summary)
                    labeled("Werte", "\(report.stability.sampleCount)")
                    labeled("Zeit im engen Bereich (TITR, 70–140 mg/dL)", percent(report.stability.timeInTightRange))
                    labeled("70–180 mg/dL", percent(report.stability.timeInRange))
                    labeled("Variationskoeffizient", cv(report.stability.coefficientOfVariationPercent))
                }

                Section("Modell") {
                    Text(report.decision.reason)
                    labeled("Prüfung", report.decision.walkForward.passed ? "bestanden" : "nicht bestanden")
                    labeled("Angewendet", report.decision.applied ? "ja, im Band" : "nein")
                    Text(RheosCoreMLAdapter.statusLine(RheosStore.shared.loadDocument().shadow))
                        .font(.footnote)
                    if let loop = RheosStore.shared.loadDataset().loopReading {
                        Text("Autosens \(format(loop.autosensRatio)), Dynamic-ISF \(loop.dynamicISF.map(format) ?? "—") mg/dL pro E. Das Band bleibt der Schnitt aus Rheos und Autosens min/max.")
                            .font(.footnote)
                    }
                }

                Section("Wochenvergleich, Schatten") {
                    Text("Rheos gegen die echten Werte und gegen den Abstand zum Ziel 100. Das ist kein zweiter simulierter Loop.")
                        .font(.footnote)
                    Button("Diese Woche berechnen") {
                        comparison = coordinator?.storeWeekComparison().summary ?? ""
                    }
                    if !comparison.isEmpty {
                        Text(comparison).font(.footnote)
                    }
                    ForEach(RheosStore.shared.loadDocument().weeklyComparisons) { week in
                        Text(week.summary).font(.footnote)
                    }
                }

                Section("Krank") {
                    Button("Gespeichertes Preset Krank starten") {
                        Task {
                            let started = await coordinator?.startSavedPreset(named: "Krank")
                            status = started ?? ""
                        }
                    }
                    Text("Nur ein Override oder Temp-Target, das du in Trio schon Krank genannt hast. Sonst passiert nichts.")
                        .font(.footnote)
                }

                Section("Glukose nach Stunde") {
                    if report.hourly.isEmpty {
                        Text("Noch keine Stundenwerte.")
                    }
                    ForEach(report.hourly) { row in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(row.hour) Uhr · Median \(format(row.medianMgdl)) mg/dL (n=\(row.count))")
                            Text("Gelernt Basal ×\(factor(report.decision.learnedFactors.basal, row.hour)), ISF ×\(factor(report.decision.learnedFactors.isf, row.hour)), KH ×\(factor(report.decision.learnedFactors.carbRatio, row.hour))".replacingOccurrences(of: ".", with: ","))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("Nacht nach später Mahlzeit") {
                    Text(report.dawn.summary)
                }

                Section("Mahlzeiten") {
                    if report.meals.isEmpty {
                        Text("Noch keine Mahlzeiten im Protokoll.")
                    }
                    ForEach(report.meals.suffix(30).reversed()) { meal in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(meal.presetKey) · \(format(meal.carbs)) g KH, \(format(meal.fat)) g Fett, \(format(meal.protein)) g Protein")
                            if !meal.note.isEmpty {
                                Text(meal.note).font(.footnote)
                            }
                            Text(mealDeltaLine(meal))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if meal.acknowledged {
                                Text("Zur Kenntnis genommen. Kein Bolus.")
                                    .font(.footnote)
                            } else {
                                Button("Gesehen, kein Bolus") {
                                    coordinator?.acknowledgeMeal(id: meal.id)
                                    reload()
                                }
                            }
                        }
                    }
                }

                Section("Hinweise") {
                    Text("TITR heißt Zeit im engen Bereich, hier 70–140 mg/dL. TIR heißt Zeit im Bereich, hier 70–180 mg/dL. Trios Statistik zeigt beides und den Variationskoeffizienten bereits. Trios Tief- und Hoch-Alarme und der Alarm „Kohlenhydrate nötig“ bleiben unverändert. Die Texte hier dosieren nicht.")
                        .font(.footnote)
                    if let patch = care.patchCheck { Text(patch).font(.footnote) }
                    if care.compressionExcluded.isEmpty {
                        Text("Keine nächtlichen Sturzwerte vom Lernen ausgenommen.")
                            .font(.footnote)
                    } else {
                        Text("\(care.compressionExcluded.count) nächtliche Sturzwerte sind vom Lernen ausgenommen. Trios Tief-Alarm bleibt aktiv.")
                            .font(.footnote)
                    }
                    if let hypo = care.hypoSuggestion { Text(hypo).font(.footnote) }
                    if let alcohol = care.alcohol { Text(alcohol).font(.footnote) }
                    ForEach(care.siteNotes, id: \.self) { note in
                        Text(note).font(.footnote)
                    }
                    TextField("Neue Pflasterstelle", text: $siteName)
                    Button("Stelle speichern") {
                        coordinator?.recordPatchSite(siteName)
                        siteName = ""
                        reload()
                    }
                    Button("Alkohol ankündigen") {
                        status = coordinator?.announce(kind: "alcohol", note: "") ?? ""
                        reload()
                    }
                    Button("Wochenbericht teilen") {
                        shareWeekly()
                    }
                }

                Section("Kontext") {
                    Text("Du musst nichts ankündigen. Scharf liest beendete Trainings, die letzte Nacht, den Ruhepuls und Glukosemuster und passt nur ISF, KH-Faktor und Basal im Band an. Health-Daten kommen verzögert.")
                        .font(.footnote)
                    if report.contexts.isEmpty {
                        Text("Gerade kein zusätzlicher Kontext über das Stundenmodell hinaus.")
                    }
                    ForEach(report.contexts) { context in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(context.title).font(.headline)
                            Text(context.summary).font(.footnote)
                        }
                    }
                    Text("Optional, nur als früher Hinweis. Kein Bolus, kein Preset.")
                        .font(.footnote)
                    Button("Sport ankündigen") { status = coordinator?.announce(kind: "sport", note: "") ?? "" }
                    Button("Mahlzeit ankündigen") { status = coordinator?.announce(kind: "meal", note: "") ?? "" }
                    if !status.isEmpty {
                        Text(status).font(.footnote)
                    }
                }

                Section("Wearables") {
                    Text("Ein Signal landet erst im Dosismodell, wenn du Ja tippst. Nein lässt es draußen. Rheos schaltet keines selbst frei.")
                        .font(.footnote)
                    ForEach(report.signals) { signal in
                        let accepted = RheosStore.shared.loadDocument().acceptedSignals.contains(signal.signal)
                        let rejected = RheosStore.shared.loadDocument().rejectedSignals.contains(signal.signal)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(signal.signal): \(signal.proposed ? "Effekt sichtbar" : "kein belastbarer Effekt")")
                            Text(signal.reason).font(.footnote).foregroundStyle(.secondary)
                            if accepted {
                                Text("Für das Dosismodell freigegeben.").font(.footnote)
                            } else if rejected {
                                Text("Nicht im Dosismodell.").font(.footnote)
                            } else if signal.proposed {
                                HStack {
                                    Button("Ja") { coordinator?.decideSignal(signal.signal, accepted: true); reload() }
                                    Button("Nein") { coordinator?.decideSignal(signal.signal, accepted: false); reload() }
                                }
                            }
                        }
                    }
                }

                Section("Körperdaten") {
                    NavigationLink("Körperdaten eingeben") {
                        RheosBodyView(resolver: resolver)
                    }
                    Text(report.body.summary).font(.footnote)
                }

                Section("Mahlzeiten-Muster") {
                    if report.mealPresets.isEmpty {
                        Text("Noch kein Muster. Rheos lernt das aus den eingetragenen Mahlzeiten, auch ohne extra Ankündigung.")
                    }
                    ForEach(report.mealPresets) { preset in
                        Text(preset.suggestion).font(.footnote)
                    }
                }

                Section("Assistent") {
                    TextField("Frage an das Protokoll", text: $question)
                    HStack {
                        RheosMicButton { question = $0 }
                        Button("Antwort") {
                        Task {
                            let result = await RheosChatEngine.reply(
                                question: question,
                                report: report,
                                resolver: resolver,
                                settingsNote: RheosTrioSettingsReader.note(resolver: resolver) + "\n" + (RheosStore.shared.loadDocument().activity?.line ?? "")
                            )
                            answer = "\(result.text)\n\nQuelle: \(result.source)"
                            suggestions = result.suggestions
                            _ = await coordinator?.proposeChatActions(
                                question: question,
                                modelKinds: result.suggestions.map(\.kind)
                            )
                            cardToken += 1
                        }
                    }
                    }
                    if !answer.isEmpty {
                        Text(answer).font(.footnote)
                    }
                    // Overrides from the chat start only through a time-boxed card below; a model
                    // suggestion here is only noted.
                    ForEach(suggestions) { suggestion in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(suggestion.text).font(.footnote)
                            Button("Notieren") {
                                Task {
                                    let confirmed = await coordinator?.confirmKind(
                                        kind: suggestion.kind,
                                        note: suggestion.text,
                                        startPreset: false
                                    )
                                    status = confirmed ?? ""
                                }
                            }
                        }
                    }
                    RheosActionCards(resolver: resolver, token: cardToken)
                }
            } else {
                Section {
                    Text("Noch kein Bericht. Im Modus Schatten oder Scharf sammelt Rheos Daten.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(appState.trioBackgroundColor(for: colorScheme))
        .navigationTitle("Rheos Vorschläge")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reload)
        .onChange(of: photo) { _, item in
            guard let item else { return }
            Task {
                let data: Data?
                do {
                    data = try await item.loadTransferable(type: Data.self)
                } catch {
                    data = nil
                }
                guard let data else {
                    status = "Das Foto konnte nicht gelesen werden."
                    return
                }
                startEstimate(.photo(data))
            }
        }
        // On the Form, not on the lazy row: the row can be recycled while the camera is up.
        .fullScreenCover(isPresented: $showCamera) {
            RheosCameraPicker(
                onImage: { data in startEstimate(.photo(data)) },
                onClose: { showCamera = false }
            )
        }
        .sheet(isPresented: $showWeeklyShare) {
            if let weeklyURL {
                ShareSheet(activityItems: [weeklyURL])
            }
        }
    }

    private var coordinator: RheosCoordinator? {
        resolver.resolve(RheosCoordinator.self)
    }

    private func reload() {
        let dataset = RheosStore.shared.loadDataset()
        let preferences = resolver.resolve(SettingsManager.self)?.preferences
        let autosensMin = preferences.map { NSDecimalNumber(decimal: $0.autosensMin).doubleValue }
            ?? RheosReference.defaultMinimumMultiplier
        let autosensMax = preferences.map { NSDecimalNumber(decimal: $0.autosensMax).doubleValue }
            ?? RheosReference.defaultMaximumMultiplier
        report = RheosReportBuilder.build(
            dataset: dataset,
            mode: RheosModeStore.current,
            bounds: RheosStore.shared.loadBounds(),
            previous: RheosStore.shared.loadApplied(),
            autosensMin: autosensMin,
            autosensMax: autosensMax,
            targets: RheosTargetLoader.schedule(resolver: resolver),
            now: Date()
        )
        care = RheosCare.report(
            dataset: dataset,
            sites: RheosStore.shared.patchSites(),
            alcoholDates: RheosStore.shared.announcements().filter { $0.kind == "alcohol" }.map(\.date),
            learned: report?.decision.reason ?? "",
            now: Date(),
            calendar: .current
        )
    }

    private func shareWeekly() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("rheos-wochenbericht.txt")
        try? care.weekly.write(to: url, atomically: true, encoding: .utf8)
        weeklyURL = url
        showWeeklyShare = true
    }

    private func labeled(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary)
        }
    }

    private func percent(_ value: Double?) -> String {
        guard let value else { return "–" }
        return String(format: "%.0f %%", value * 100)
    }

    private func cv(_ value: Double?) -> String {
        guard let value else { return "–" }
        return String(format: "%.0f %%", value)
    }

    private var mealSection: some View {
        Section("Mahlzeit") {
            TextField("Beschreibung oder Gramm", text: $mealNote)
            TextField("Kohlenhydrate g", text: trackedMeal($mealCarbs, .carbs))
            TextField("Fett g", text: trackedMeal($mealFat, .fat))
            TextField("Protein g", text: trackedMeal($mealProtein, .protein))
            HStack {
                PhotosPicker(selection: $photo, matching: .images) {
                    Text("Foto")
                }
                Button("Kamera") {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        showCamera = true
                    } else {
                        status = "Keine Kamera auf diesem Gerät. Bitte Foto oder Gramm verwenden."
                    }
                }
                RheosMicButton { mealNote = $0 }
            }
            // Borderless, so a tap in this row hits only the button under the finger.
            .buttonStyle(.borderless)
            if !status.isEmpty {
                Text(status).font(.footnote)
            }
            Button("Beschreibung schätzen") { startEstimate(.text(mealNote)) }
            Button("In den Kohlenhydrat-Bildschirm legen") { stageMeal(nil, open: true) }
            Button("Alkohol markieren") {
                status = coordinator?.announce(kind: "alcohol", note: "Alkohol") ?? ""
            }
            Button("Stress markieren") {
                status = coordinator?.announce(kind: "stress", note: "Stress") ?? ""
            }
            Text(RheosFPUSplit.proposal(
                hour: Calendar.current.component(.hour, from: Date()),
                fat: number(mealFat),
                protein: number(mealProtein)
            ))
            .font(.footnote)
        }
    }

    /// A binding that marks the field as typed by the person. Filling it from code does not.
    private func trackedMeal(_ value: Binding<String>, _ field: RheosMealField) -> Binding<String> {
        Binding(
            get: { value.wrappedValue },
            set: { newValue in
                if newValue != value.wrappedValue { mealEdited.insert(field) }
                value.wrappedValue = newValue
            }
        )
    }

    /// Learned grams at once, then the remote/Apple estimate. Fills fields only, never a bolus.
    private func startEstimate(_ request: RheosMealRequest) {
        if case let .text(text) = request, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            status = "Bitte eine Beschreibung oder Gramm eintragen."
            return
        }
        estimateTask?.cancel()
        let id = UUID()
        estimateID = id
        mealEdited = []
        let instant = RheosMealInstant.estimate(kind: nil)
        fillMeal(instant.meal, emptyOnly: true)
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
            if let estimate = result.0 {
                let kept = !mealEdited.isEmpty ? " Deine Eingaben sind geblieben." : ""
                fillMeal(estimate, emptyOnly: false)
                status = "Quelle: \(result.1).\(kept) Tippe auf den Kohlenhydrat-Bildschirm."
            } else if !result.1.isEmpty {
                status = result.1 + " Die Sofort-Schätzung bleibt stehen, bitte prüfen."
            }
        }
    }

    /// Writes the grams into fields the person has not typed into meanwhile.
    /// `emptyOnly` also keeps every field that already holds a value.
    private func fillMeal(_ meal: RheosMealEstimate, emptyOnly: Bool) {
        let typed = mealEdited
        func merged(_ current: String, _ value: Double, _ field: RheosMealField) -> String {
            if typed.contains(field) { return current }
            if emptyOnly, !current.trimmingCharacters(in: .whitespaces).isEmpty { return current }
            return format(value)
        }
        mealCarbs = merged(mealCarbs, meal.carbs, .carbs)
        mealFat = merged(mealFat, meal.fat, .fat)
        mealProtein = merged(mealProtein, meal.protein, .protein)
    }

    private func stageMeal(_ estimate: RheosMealEstimate?, open: Bool) {
        estimateTask?.cancel()
        estimateTask = nil
        estimateID = UUID()
        let carbs = estimate?.carbs ?? number(mealCarbs)
        let fat = estimate?.fat ?? number(mealFat)
        let protein = estimate?.protein ?? number(mealProtein)
        let hour = Calendar.current.component(.hour, from: Date())
        let draft = RheosMealEstimate(
            carbs: carbs,
            fat: fat,
            protein: protein,
            kcal: estimate?.kcal ?? (4 * carbs + 9 * fat + 4 * protein),
            note: RheosFPUSplit.proposal(hour: hour, fat: fat, protein: protein)
        )
        if let problem = RheosMealHandoff.saveForTreatments(draft) {
            status = problem
            return
        }
        status = "Werte liegen im Kohlenhydrat-Bildschirm bereit. Speichern dort übernimmt Trios FPU. Rheos gibt keinen Bolus."
        guard open else { return }
        resolver.resolve(Router.self)?.mainModalScreen.send(.treatmentView)
        debug(.default, "Rheos opened Treatments from suggestions")
    }

    private func number(_ text: String) -> Double {
        Double(text.replacingOccurrences(of: ",", with: ".")) ?? 0
    }

    private func format(_ value: Double) -> String {
        String(format: "%.0f", value)
    }

    private func factor(_ values: [Double], _ hour: Int) -> String {
        guard values.count == 24, (0 ..< 24).contains(hour) else { return "1,00" }
        return String(format: "%.2f", values[hour]).replacingOccurrences(of: ".", with: ",")
    }

    private func mealDeltaLine(_ meal: RheosMealOutcome) -> String {
        let now = Date()
        let two = RheosMealDelta.text(meal.delta2h, due: meal.date.addingTimeInterval(2 * 3600 + RheosMealDelta.windowSeconds), now: now)
        let four = RheosMealDelta.text(meal.delta4h, due: meal.date.addingTimeInterval(4 * 3600 + RheosMealDelta.windowSeconds), now: now)
        let morning: String
        if calendarHour(meal.date) >= 20, let nextMorning = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: meal.date)),
           let atFour = Calendar.current.date(bySettingHour: 4, minute: 20, second: 0, of: nextMorning) {
            morning = RheosMealDelta.text(meal.riseAt4am, due: atFour, now: now)
        } else {
            morning = RheosMealDelta.text(meal.riseAt4am, due: meal.date, now: now)
        }
        return "Δ 2 h \(two) · Δ 4 h \(four) · 4 Uhr \(morning)"
    }

    private func calendarHour(_ date: Date) -> Int {
        Calendar.current.component(.hour, from: date)
    }
}

/// The open chat cards: Rheos proposes, the person decides. A card runs only on „Bestätigen“;
/// „Abbrechen“ changes nothing. `token` changes after each chat answer so the list reloads.
struct RheosActionCards: View {
    let resolver: Resolver
    var token: Int = 0

    @State private var actions: [RheosChatAction] = []
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        Group {
            ForEach(actions) { action in
                VStack(alignment: .leading, spacing: 6) {
                    Text(action.title).font(.subheadline)
                    Text(action.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Bestätigen") { decide(action, confirm: true) }
                            .buttonStyle(.borderedProminent)
                        Button("Abbrechen") { decide(action, confirm: false) }
                            .buttonStyle(.bordered)
                    }
                    .disabled(busy)
                }
            }
            if !status.isEmpty {
                Text(status).font(.footnote)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: token) { _, _ in reload() }
    }

    private func reload() {
        actions = resolver.resolve(RheosCoordinator.self)?.openChatActions() ?? []
    }

    private func decide(_ action: RheosChatAction, confirm: Bool) {
        guard confirm else {
            status = resolver.resolve(RheosCoordinator.self)?.cancelChatAction(id: action.id)
                ?? "Rheos ist nicht erreichbar. Nichts geändert."
            reload()
            return
        }
        busy = true
        Task {
            let text = await resolver.resolve(RheosCoordinator.self)?.confirmChatAction(id: action.id)
            status = text ?? "Rheos ist nicht erreichbar. Nichts geändert."
            busy = false
            reload()
        }
    }
}
