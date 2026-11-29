import Foundation
import HealthKit
import LoopKit
import Swinject
import UIKit

/// Starts Rheos logging when the mode is not Aus.
///
/// Refresh reads Trio's stored therapy data and HealthKit. It does not enact
/// insulin. The only automatic dosing effect is the profile hook in
/// `OpenAPS.createProfiles`, and only while Scharf is on and the model passed.
final class RheosCoordinator {
    private let resolver: Resolver
    private var started = false
    private var isRefreshing = false
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    private var careReport: RheosCareReport?
    private var chatSuggestions: [RheosChatSuggestion] = []
    private var watchChatReply = ""
    private var illness: RheosIllness.Warning?
    private var latestActivity: RheosActivitySnapshot?

    init(resolver: Resolver) {
        self.resolver = resolver
    }

    func start() {
        guard !started else { return }
        started = true
        RheosStore.shared.backupDirectory = { RheosICloudBackup.directory() }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 20, repeating: 15 * 60)
        timer.setEventHandler { [weak self] in
            Task.detached(priority: .utility) { await self?.refresh() }
        }
        timer.resume()
        self.timer = timer

        let center: Foundation.NotificationCenter = Foundation.NotificationCenter.default
        let modeName: Foundation.Notification.Name = Foundation.Notification.Name.rheosModeDidChange
        let foregroundName: Foundation.Notification.Name = UIApplication.willEnterForegroundNotification
        let mainQueue: OperationQueue = OperationQueue.main
        observers.append(center.addObserver(forName: modeName, object: nil, queue: mainQueue) { [weak self] (_: Foundation.Notification) in
            Task.detached(priority: .utility) { await self?.refresh(force: true) }
        })
        observers.append(center.addObserver(
            forName: foregroundName,
            object: nil,
            queue: mainQueue
        ) { [weak self] (_: Foundation.Notification) in
            Task.detached(priority: .utility) { await self?.refresh() }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: mainQueue
        ) { (_: Foundation.Notification) in
            RheosStore.shared.flush()
        })
        Task.detached(priority: .utility) { [weak self] in await self?.refresh(force: true) }
    }

    func setMode(_ mode: RheosMode) {
        RheosModeStore.set(mode)
        var state = RheosStore.shared.loadDocument()
        state.scharfSince = mode == .scharf ? Date() : nil
        RheosStore.shared.saveDocument(state)
    }

    func scharfPreview() -> String {
        let store = RheosStore.shared
        let state = store.loadDocument()
        let dataset = state.dataset
        let bounds = state.bounds.sanitized()
        let targets = RheosTargetLoader.schedule(resolver: resolver)
        let decision = RheosLearner.evaluate(
            dataset: dataset,
            mode: .scharf,
            bounds: bounds,
            previous: state.applied,
            autosensMin: autosensMin(),
            autosensMax: autosensMax(),
            targets: targets,
            scharfSince: Date(),
            scheduledBasal: scheduledBasalByHour(),
            now: Date()
        )
        let step = RheosRamp.maxStep(now: Date(), scharfSince: Date(), bounds: bounds, calendar: .current)
        return RheosRamp.preview(learned: decision.learnedFactors, step: step, shadow: state.shadow)
    }

    /// Reads Trio's data and HealthKit and runs the learning. The learning is hourly in nature,
    /// so a timer tick or an app switch within 25 minutes of the last run does nothing. Training
    /// the model on 45 days at every app switch kept the CPU busy in the background, where iOS
    /// ends an app that uses too much of it. A mode change or the settings button forces a run.
    func refresh(force: Bool = false) async {
        guard RheosModeStore.current != .aus else { return }
        guard beginRefresh(force: force) else { return }
        defer { endRefresh() }

        let store = RheosStore.shared
        let previous = store.loadDataset()
        var dataset = await RheosSnapshotReader.read()
        var acknowledged: [String: Bool] = [:]
        for meal in previous.meals {
            acknowledged[meal.id] = meal.acknowledged
        }
        dataset.meals = dataset.meals.map { meal in
            var copy = meal
            copy.acknowledged = acknowledged[meal.id] ?? false
            return copy
        }
        dataset.body = previous.body
        dataset.bodyHistory = previous.bodyHistory
        let now = Date()
        dataset.loopReading = RheosLoopFactorLoader.reading(resolver: resolver, states: dataset.states, now: now)
        let scharfSince = store.loadDocument().scharfSince

        if let healthStore = resolver.resolve(HKHealthStore.self) {
            await RheosHealthReader.requestReadAccess(store: healthStore)
            let health = await RheosHealthReader.read(store: healthStore)
            if health.days.isEmpty, health.workouts.isEmpty, health.sleep.isEmpty {
                // A locked iPhone reads nothing from Health; keep what was there instead of clearing it.
                dataset.wearableDays = previous.wearableDays
                dataset.workouts = previous.workouts
                dataset.sleep = previous.sleep
            } else {
                // Recovery from each night's sleep window against the person's own last 60 nights.
                let nights = await RheosHealthReader.nights(store: healthStore, now: now)
                dataset.wearableDays = RheosRecovery.annotate(health.days, nights: nights, calendar: .current)
                dataset.workouts = health.workouts
                dataset.sleep = health.sleep
            }
            let measured = await RheosHealthReader.readBody(store: healthStore, now: now)
            let windows = await RheosHealthReader.recentSteps(store: healthStore, now: now)
            let heart = await RheosHealthReader.recentHeartRate(store: healthStore, now: now)
            let resting = dataset.wearableDays.compactMap(\.restingHeartRate).last
            let iob = dataset.states.max { $0.date < $1.date }?.iob
            latestActivity = RheosActivityReport.snapshot(
                windows: windows,
                heartRate: heart,
                restingHeartRate: resting,
                sleep: dataset.sleep,
                iob: iob,
                now: now,
                calendar: .current
            )
            let merged = RheosBodyRecord.merging(current: previous.body, health: measured)
            if !RheosBodyRecord.sameMeasurements(merged, previous.body) {
                dataset.body = merged
                dataset.bodyHistory = RheosBodyRecord.appending(
                    previous.bodyHistory,
                    inputs: merged,
                    source: "health",
                    now: now
                )
            }
        } else {
            dataset.wearableDays = previous.wearableDays
            dataset.workouts = previous.workouts
            dataset.sleep = previous.sleep
        }

        store.saveDataset(dataset, now: now)
        let accepted = store.loadDocument().acceptedSignals
        let basalByHour = scheduledBasalByHour()
        // Illness early warning plus sustained resistance, before learning: a likely illness holds
        // the base model still. A flag and a question only; it never doses and starts nothing.
        let illnessWarning = RheosIllness.check(dataset: dataset, scheduledBasal: basalByHour, now: now, calendar: .current)
        storeIllness(illnessWarning)
        let resistance = RheosResistanceCheck.assess(
            dataset: dataset,
            scheduledBasal: basalByHour,
            illness: illnessWarning,
            now: now,
            calendar: .current
        )
        let fit = RheosCoreModel.fit(
            dataset: RheosOverrideLearning.baseLearningSet(
                RheosDataQuality.excludingUnusable(dataset, sites: store.patchSites(), calendar: .current, now: now),
                now: now
            ),
            targets: RheosTargetLoader.schedule(resolver: resolver),
            band: store.loadBounds().effectiveRange(autosensMin: autosensMin(), autosensMax: autosensMax()),
            acceptedSignals: accepted,
            trainNetwork: !ProcessInfo.processInfo.isLowPowerModeEnabled,
            calendar: .current
        )
        let decision = RheosLearner.evaluate(
            dataset: dataset,
            mode: RheosModeStore.current,
            bounds: store.loadBounds(),
            previous: store.loadApplied(),
            autosensMin: autosensMin(),
            autosensMax: autosensMax(),
            targets: RheosTargetLoader.schedule(resolver: resolver),
            scharfSince: scharfSince,
            acceptedSignals: store.loadDocument().acceptedSignals,
            dynamicISFOn: resolver.resolve(SettingsManager.self)?.preferences.useNewFormula == true,
            wake: store.loadDocument().wake,
            sites: store.patchSites(),
            lateDigestion: store.loadDocument().lateDigestion,
            scheduledBasal: basalByHour,
            coreFit: fit,
            resistance: resistance,
            now: now
        )
        store.saveDecision(decision)
        // Rheos Pilot replays the stored loops in shadow. It reads, scores and stores a report only.
        RheosPilot.save(RheosPilot.evaluate(
            dataset: dataset,
            scheduledBasal: scheduledBasalByHour(),
            profileISF: profileISFByHour(),
            learnedISF: decision.fittedISF ?? decision.learnedFactors.isf,
            now: now,
            calendar: .current
        ))
        var recorded = store.loadDocument()
        recorded.shadow = RheosShadowStatus(
            trained: fit.trained,
            source: fit.chosen,
            mae: fit.weights.mae,
            networkMAE: fit.weights.networkMAE,
            ridgeMAE: fit.weights.ridgeMAE,
            baselineMAE: fit.weights.baselineMAE,
            sampleCount: fit.weights.sampleCount
        )
        recorded.coreWeights = fit.weights
        if let latestActivity {
            recorded.activity = latestActivity
        }
        recorded.resistance = resistance
        // Each preset learns on its own, from its runs, apart from the base model.
        recorded.presetOutcomes = RheosPresetLearning.outcomes(
            dataset: dataset,
            scheduledBasal: basalByHour,
            previous: recorded.presetOutcomes,
            now: now,
            calendar: .current
        )
        store.saveDocument(recorded)
        if let movement = RheosStepActivity.movementNote(
            status: RheosStepActivity.Status(rawValue: latestActivity?.status ?? "") ?? .unknown,
            iob: dataset.states.max { $0.date < $1.date }?.iob
        ) {
            RheosCareNotifier.postPlain(id: "rheos.suggestion.movement", body: movement)
        }
        let care = RheosCare.report(
            dataset: dataset,
            sites: store.patchSites(),
            alcoholDates: store.announcements().filter { $0.kind == "alcohol" }.map(\.date),
            learned: decision.reason,
            now: now,
            calendar: .current
        )
        RheosCareNotifier.post(care)
        let sunday = UserDefaults.standard.bool(forKey: RheosCareNotifier.sundayKey)
            && Calendar.current.component(.weekday, from: now) == 1
        let weeklyText: String
        if sunday {
            let prose = await weeklyProse(care.weekly)
            weeklyText = prose.0
        } else {
            weeklyText = care.weekly
        }
        RheosCareNotifier.sundayReport(enabled: sunday, text: weeklyText, now: now)
        promptExpiredPresets(now: now)
        recordHour(dataset: dataset, decision: decision, now: now)
        postUpkeep(dataset: dataset, now: now)
        // One wake per night: the end of the main sleep, not the end of every sleep-stage segment.
        let ends = RheosWake.wakeTimes(sleep: dataset.sleep)
        updateWake(samples: RheosWake.samples(glucose: dataset.glucose, sleepEnds: ends, calendar: .current), lastWake: ends.max())
        refreshOpenUAM(dataset: dataset, now: now)
        replaceCare(care)
        let before = store.loadApplied()?.factors
        if decision.applied {
            // Persist the slow model. The context nudge stays in the decision
            // the profile hook reads, and is recomputed next time.
            let next = decision.slowFactors ?? decision.factors
            store.saveApplied(RheosAppliedState(factors: next, appliedAt: now))
            recordFactorChange(from: before ?? .identity, to: next, reason: decision.reason, undoable: true, now: now)
        } else {
            store.clearAppliedFactors()
            if let before, !before.isIdentity {
                recordFactorChange(from: before, to: .identity, reason: decision.reason, undoable: false, now: now)
            }
        }
    }

    // MARK: Protokoll

    /// Adds a Protokoll row when the applied factors really changed.
    private func recordFactorChange(
        from old: RheosHourlyFactors,
        to new: RheosHourlyFactors,
        reason: String,
        undoable: Bool,
        now: Date
    ) {
        guard RheosChangeLog.materiallyDifferent(old, new) else { return }
        let text = RheosChangeLog.describe(old: old, new: new)
        var state = RheosStore.shared.loadDocument()
        state.changeLog = RheosChangeLog.appending(state.changeLog, RheosChangeRecord(
            id: UUID().uuidString,
            date: now,
            kind: "factors",
            what: text.what,
            old: text.old,
            new: text.new,
            reason: String(reason.prefix(400)),
            previousFactors: old,
            newFactors: new,
            undoable: undoable
        ))
        RheosStore.shared.saveDocument(state)
    }

    func changeLog() -> [RheosChangeRecord] {
        RheosStore.shared.loadDocument().changeLog ?? []
    }

    func presetOutcomes() -> [RheosPresetOutcome] {
        RheosStore.shared.loadDocument().presetOutcomes ?? []
    }

    func latestResistance() -> RheosResistance? {
        RheosStore.shared.loadDocument().resistance
    }

    /// Synchronous so NSLock is not taken inside an async function.
    private func refreshIsRunning() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return isRefreshing
    }

    /// Restores the value before the change. Only the newest change of a kind, never while
    /// Handy-frei runs. Rheos learns on from the restored value the next day.
    func undoChange(id: String) async -> String {
        guard !Self.handyFreiRunning else { return Self.handyFreiRefusal }
        guard !refreshIsRunning() else {
            return "Rheos rechnet gerade. Bitte in einer Minute noch einmal. Nichts geändert."
        }
        let state = RheosStore.shared.loadDocument()
        let log = state.changeLog ?? []
        guard let record = log.first(where: { $0.id == id }) else { return "Eintrag nicht gefunden. Nichts geändert." }
        guard RheosChangeLog.canUndo(record, in: log) else {
            return "Nur die letzte Änderung dieser Art lässt sich rückgängig machen. Nichts geändert."
        }
        let now = Date()
        switch record.kind {
        case "factors":
            let restored = record.previousFactors ?? .identity
            var next = RheosStore.shared.loadDocument()
            next.applied = RheosAppliedState(factors: restored, appliedAt: now)
            if var decision = next.decision {
                let band = decision.bandMinimum ... max(decision.bandMinimum, decision.bandMaximum)
                decision.factors = restored.clamped(to: band)
                decision.slowFactors = restored
                decision.reason = "Rückgängig gemacht: \(record.what) wieder \(record.old). " + decision.reason
                next.decision = decision
            }
            next.changeLog = markUndone(next.changeLog, id: id, now: now, record: record)
            RheosStore.shared.saveDocument(next)
            return "Zurück auf \(record.old). Gilt ab dem nächsten Loop. Rheos lernt ab morgen von hier aus weiter. Kein Bolus."
        case "limit":
            guard let bounds = record.previousBounds else { return "Alter Wert fehlt. Nichts geändert." }
            var next = RheosStore.shared.loadDocument()
            next.bounds = bounds.sanitized()
            next.changeLog = markUndone(next.changeLog, id: id, now: now, record: record)
            RheosStore.shared.saveDocument(next)
            return "Grenze wieder \(record.old). Kein Bolus."
        case "basalProfile":
            guard let minutes = record.previousBasalMinutes, let rates = record.previousBasalRates,
                  minutes.count == rates.count, !minutes.isEmpty
            else { return "Altes Basalprofil fehlt. Nichts geändert." }
            let entries = zip(minutes, rates).map { minute, rate in
                BasalProfileEntry(
                    start: String(format: "%02d:%02d:00", minute / 60, minute % 60),
                    minutes: minute,
                    rate: Decimal(rate)
                )
            }
            guard await writeBasalProfile(entries) else {
                return "Die Pumpe hat das alte Basalprofil nicht übernommen. Es bleibt das aktuelle."
            }
            var next = RheosStore.shared.loadDocument()
            next.changeLog = markUndone(next.changeLog, id: id, now: now, record: record)
            RheosStore.shared.saveDocument(next)
            return "Altes Basalprofil wieder in Trio und an der Pumpe. Kein Bolus."
        default:
            return "Diese Änderung lässt sich nicht rückgängig machen."
        }
    }

    private func markUndone(_ log: [RheosChangeRecord]?, id: String, now: Date, record: RheosChangeRecord) -> [RheosChangeRecord] {
        var copy = log ?? []
        if let index = copy.firstIndex(where: { $0.id == id }) {
            copy[index].undoneAt = now
        }
        return RheosChangeLog.appending(copy, RheosChangeRecord(
            id: UUID().uuidString,
            date: now,
            kind: "undo",
            what: "Rückgängig: \(record.what)",
            old: record.new,
            new: record.old,
            reason: "Von dir im Protokoll zurückgenommen.",
            undoable: false
        ))
    }

    // MARK: Limits beyond ±30 % (chat proposal, step 4)

    /// Hook for the chat: a limit beyond Rheos' own ±30 % becomes an open proposal the person must
    /// confirm. Nil when the factor is within ±30 %, which Rheos may use on its own.
    func proposeLimit(factor: Double, reason: String) -> RheosCapProposal? {
        guard let proposal = RheosCaps.proposal(factor: factor, reason: reason, now: Date()) else { return nil }
        var state = RheosStore.shared.loadDocument()
        var list = state.capProposals ?? []
        list.removeAll { $0.id == proposal.id }
        list.append(proposal)
        if list.count > 50 { list.removeFirst(list.count - 50) }
        state.capProposals = list
        RheosStore.shared.saveDocument(state)
        return proposal
    }

    func openLimitProposals() -> [RheosCapProposal] {
        (RheosStore.shared.loadDocument().capProposals ?? []).filter(\.isOpen)
    }

    /// The person said yes in the chat. Writes only Rheos' own band, never a Trio setting.
    /// Trio's autosens min/max still bound it.
    func confirmLimitProposal(id: String) -> String {
        guard !Self.handyFreiRunning else { return Self.handyFreiRefusal }
        var state = RheosStore.shared.loadDocument()
        guard var list = state.capProposals, let index = list.firstIndex(where: { $0.id == id }), list[index].isOpen else {
            return "Kein offener Vorschlag. Nichts geändert."
        }
        let now = Date()
        let previous = state.bounds
        let next = RheosCaps.applying(list[index], to: previous)
        list[index].status = "confirmed"
        list[index].decidedAt = now
        state.capProposals = list
        state.bounds = next
        state.changeLog = RheosChangeLog.appending(state.changeLog, RheosChangeRecord(
            id: UUID().uuidString,
            date: now,
            kind: "limit",
            what: "Rheos-Grenze über ±30 %",
            old: "\(RheosChangeLog.number(previous.capRange.lowerBound))–\(RheosChangeLog.number(previous.capRange.upperBound))",
            new: "\(RheosChangeLog.number(next.capRange.lowerBound))–\(RheosChangeLog.number(next.capRange.upperBound))",
            reason: list[index].reason,
            previousBounds: previous,
            undoable: true
        ))
        RheosStore.shared.saveDocument(state)
        return "Bestätigt: \(RheosCaps.describe(list[index])). Trios Autosens-Grenzen gelten weiter. Kein Bolus."
    }

    func rejectLimitProposal(id: String) -> String {
        var state = RheosStore.shared.loadDocument()
        guard var list = state.capProposals, let index = list.firstIndex(where: { $0.id == id }), list[index].isOpen else {
            return "Kein offener Vorschlag."
        }
        list[index].status = "rejected"
        list[index].decidedAt = Date()
        state.capProposals = list
        RheosStore.shared.saveDocument(state)
        return "Abgelehnt. Rheos bleibt bei ±30 %."
    }

    /// True while the watch runs Handy-frei, or its log has not been imported yet. Rheos then writes
    /// no Trio setting, override, temp target or basal profile; everything stays as the iPhone had it.
    static var handyFreiRunning: Bool {
        HandyFreiGate.phoneLoopPaused || HandyFreiPhone.radioIsHandedOff || HandyFreiPhone.awaitingImport
    }

    static let handyFreiRefusal = "Handy-frei läuft auf der Uhr. Das iPhone ändert jetzt keine Trio-Einstellung und kein Override. Nichts geändert."

    /// Optional note. It does not deliver insulin.
    /// Scharf already adjusts ISF, carb ratio and basal from data without this.
    /// The watch uses this same method. A suggestion id only removes that row from the watch list.
    /// `startPreset` is true only for an explicit „Preset starten“ confirmation; otherwise a preset
    /// kind is only noted.
    func confirmKind(kind: String, note: String, suggestionID: String? = nil, startPreset: Bool) async -> String {
        switch kind {
        case "uam-meal", "uam-late", "uam-other", "uam-speech":
            return answerUAM(kind: kind, speech: note, suggestionID: suggestionID)
        case "absorption":
            return confirmAbsorption(suggestionID: suggestionID)
        case "night":
            return acknowledgeNight(suggestionID: suggestionID)
        default:
            break
        }
        let noted = announce(kind: kind, note: note, suggestionID: suggestionID)
        let presetName: String?
        switch kind {
        case "sport":
            presetName = "Sport"
        case "showtime":
            presetName = "Showtime"
        case "krank":
            presetName = "Krank"
        default:
            return noted
        }
        guard let presetName else { return noted }
        guard startPreset else {
            return noted + "\nNur notiert. Das Preset „\(presetName)“ startet nur mit „Preset starten“."
        }
        guard RheosModeStore.current == .scharf else {
            return noted + "\nSchatten. Das Preset wäre gestartet. Nichts geändert."
        }
        let preset = await startSavedPreset(named: presetName)
        return noted + "\n" + preset
    }

    /// Starts a saved preset by name or by meaning („Grippe“ finds „Krank“). Refused while Handy-frei runs.
    func startSavedPreset(named name: String) async -> String {
        guard !Self.handyFreiRunning else { return Self.handyFreiRefusal }
        guard let manager = resolver.resolve(AdjustmentManager.self) else {
            return "Die Trio-Anpassungen sind nicht erreichbar. Nichts geändert."
        }
        let now = Date()
        do {
            let outcome = try await manager.activateOverride(.presetName(name), source: .app)
            remember(name: name, outcome: outcome, now: now)
            return RheosPresetPlan.startedMessage(name: name, kind: "Override")
        } catch AdjustmentError.presetNotFound {
            do {
                let outcome = try await manager.activateTempTarget(.presetName(name), source: .app)
                remember(name: name, outcome: outcome, now: now)
                return RheosPresetPlan.startedMessage(name: name, kind: "Temp-Target")
            } catch AdjustmentError.presetNotFound {
                return RheosPresetPlan.missingMessage(name: name)
            } catch {
                return "Temp-Target „\(name)“ konnte nicht starten. \(error.localizedDescription)"
            }
        } catch {
            return "Override „\(name)“ konnte nicht starten. \(error.localizedDescription)"
        }
    }

    func decideSignal(_ name: String, accepted: Bool) {
        guard RheosSignalCatalog.names.contains(name) else { return }
        var state = RheosStore.shared.loadDocument()
        state.acceptedSignals.removeAll { $0 == name }
        state.rejectedSignals.removeAll { $0 == name }
        if accepted {
            state.acceptedSignals.append(name)
        } else {
            state.rejectedSignals.append(name)
        }
        RheosStore.shared.saveDocument(state)
    }

    func storeWeekComparison(now: Date = Date()) -> RheosWeekComparison {
        let store = RheosStore.shared
        var state = store.loadDocument()
        let bounds = state.bounds.sanitized()
        let fit = RheosCoreModel.fit(
            dataset: state.dataset,
            targets: RheosTargetLoader.schedule(resolver: resolver),
            band: bounds.effectiveRange(autosensMin: autosensMin(), autosensMax: autosensMax()),
            acceptedSignals: state.acceptedSignals,
            calendar: .current
        )
        let comparison = RheosShadowCompare.week(dataset: state.dataset, fit: fit, now: now, calendar: .current)
        state.weeklyComparisons.removeAll { $0.id == comparison.id }
        state.weeklyComparisons.append(comparison)
        store.saveDocument(state)
        return comparison
    }

    func announce(kind: String, note: String, suggestionID: String? = nil) -> String {
        guard RheosWatchMessages.allowedKinds.contains(kind) else {
            return "Unbekannter Hinweis. Nichts gespeichert und kein Bolus."
        }
        let text = announcementText(kind: kind)
        RheosStore.shared.addAnnouncement(
            RheosAnnouncement(id: UUID().uuidString, date: Date(), kind: kind, note: note)
        )
        noteConfirmation(text)
        dismissWatchSuggestion(id: suggestionID)
        return text
    }

    /// The user declined a suggestion. The note is stored and nothing is dosed.
    func reject(kind: String, note: String, suggestionID: String? = nil) -> String {
        guard RheosWatchMessages.allowedKinds.contains(kind) else {
            return "Unbekannter Hinweis. Nichts gespeichert und kein Bolus."
        }
        let text = "Abgelehnt: \(kind). Kein Bolus und keine Änderung der Grenzen."
        RheosStore.shared.addAnnouncement(
            RheosAnnouncement(id: UUID().uuidString, date: Date(), kind: "reject", note: "\(kind): \(note)")
        )
        noteConfirmation(text)
        dismissWatchSuggestion(id: suggestionID)
        return text
    }

    /// Short reply for the watch. The model can only add confirmable notes, never a bolus.
    func replyFromWatch(question: String) async -> String {
        let trimmed = String(question.trimmingCharacters(in: .whitespacesAndNewlines).prefix(240))
        guard !trimmed.isEmpty else { return "" }
        if RheosStore.shared.loadDocument().openUAM != nil {
            let kind = RheosUAM.interpret(trimmed)
            return answerUAM(kind: kind.rawValue, speech: trimmed, suggestionID: nil)
        }
        let store = RheosStore.shared
        let report = RheosReportBuilder.build(
            dataset: store.loadDataset(),
            mode: RheosModeStore.current,
            bounds: store.loadBounds(),
            previous: store.loadApplied(),
            autosensMin: autosensMin(),
            autosensMax: autosensMax(),
            targets: RheosTargetLoader.schedule(resolver: resolver),
            now: Date()
        )
        let result = await RheosChatEngine.reply(
            question: trimmed,
            report: report,
            resolver: resolver,
            settingsNote: RheosTrioSettingsReader.note(resolver: resolver) + "\n" + (RheosStore.shared.loadDocument().activity?.line ?? "")
        )
        let reply = String(result.text.prefix(280))
        storeWatchChat(reply: reply, suggestions: result.suggestions)
        return reply
    }

    /// Synchronous so NSLock is not taken inside an async function.
    private func remember(name: String, outcome: AdjustmentOutcome, now: Date) {
        let minutes = outcome.started?.duration.map { NSDecimalNumber(decimal: $0).doubleValue }
        var state = RheosStore.shared.loadDocument()
        state.presetRuns.append(
            RheosPresetRun(
                id: UUID().uuidString,
                name: name,
                started: now,
                ends: RheosPresetPlan.ends(started: now, minutes: minutes),
                prompted: false
            )
        )
        RheosStore.shared.saveDocument(state)
    }

    private func promptExpiredPresets(now: Date) {
        var state = RheosStore.shared.loadDocument()
        var changed = false
        for index in state.presetRuns.indices where !state.presetRuns[index].prompted && state.presetRuns[index].ends <= now {
            RheosCareNotifier.extendPreset(name: state.presetRuns[index].name)
            state.presetRuns[index].prompted = true
            changed = true
        }
        if changed { RheosStore.shared.saveDocument(state) }
    }

    /// The pump's scheduled basal per clock hour (U/h, mean of the hour), from Trio's basal file.
    /// Empty when there is no file, which leaves the delivered-basal estimate out.
    private func scheduledBasalByHour() -> [Double] {
        let profile = resolver.resolve(FileStorage.self)?
            .retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []
        let sorted = profile.sorted { $0.minutes < $1.minutes }
        guard let latest = sorted.last else { return [] }
        func rate(atMinute minute: Int) -> Double {
            let entry = sorted.last(where: { $0.minutes <= minute }) ?? latest
            return NSDecimalNumber(decimal: entry.rate).doubleValue
        }
        return (0 ..< 24).map { hour in
            [0, 15, 30, 45].map { rate(atMinute: hour * 60 + $0) }.reduce(0, +) / 4
        }
    }

    /// Trio's ISF schedule per clock hour in mg/dL per unit, for the Pilot's ISF comparison.
    private func profileISFByHour() -> [Double] {
        guard let schedule = resolver.resolve(FileStorage.self)?
            .retrieve(OpenAPS.Settings.insulinSensitivities, as: InsulinSensitivities.self) else { return [] }
        let sorted = schedule.sensitivities.sorted { $0.offset < $1.offset }
        guard let latest = sorted.last else { return [] }
        let scale = schedule.units == .mmolL ? 18.0182 : 1
        return (0 ..< 24).map { hour in
            let entry = sorted.last(where: { $0.offset <= hour * 60 }) ?? latest
            return NSDecimalNumber(decimal: entry.sensitivity).doubleValue * scale
        }
    }

    func basalProposal() -> RheosBasalProposal {
        let state = RheosStore.shared.loadDocument()
        let storage = resolver.resolve(FileStorage.self)
        let profile = storage?.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []
        let rates = profile.map { (minutes: $0.minutes, rate: NSDecimalNumber(decimal: $0.rate).doubleValue) }
        let factors = state.decision?.learnedFactors.basal ?? Array(repeating: 1, count: 24)
        let dawn = state.wake?.kind == RheosWakeKind.dawn.rawValue
            ? "Der morgendliche Anstieg hängt an der Uhrzeit und steckt in diesem Stundenprofil. "
            : "Ein Anstieg nach dem Aufwachen ist kein neues Basalprofil. "
        return RheosBasalRecommendation.propose(
            rates: rates,
            factors: factors,
            previous: state.lastProposedBasal,
            dawnNote: dawn
        )
    }

    func adoptBasalProposal() async -> String {
        guard !Self.handyFreiRunning else { return Self.handyFreiRefusal }
        let night = RheosNightReview.check(
            glucose: RheosStore.shared.loadDataset().glucose,
            now: Date(),
            calendar: .current
        )
        let today = RheosNightReview.dayKey(Date(), calendar: .current)
        if RheosNightReview.blocksBasalChange(
            show: night.shouldShowBeforeBasal,
            acknowledgedDay: RheosStore.shared.loadDocument().nightCheckDay,
            today: today
        ) {
            return night.summary
        }
        let proposal = basalProposal()
        guard proposal.material || proposal.slots.contains(where: { $0.proposed > 0 }) else {
            return "Nichts zu übernehmen."
        }
        let entries = proposal.slots.filter { $0.proposed > 0 }.map {
            BasalProfileEntry(start: String(format: "%02d:00:00", $0.hour), minutes: $0.hour * 60, rate: Decimal($0.proposed))
        }
        guard !entries.isEmpty, let storage = resolver.resolve(FileStorage.self) else {
            return "Basalprofil nicht gefunden. Nichts geschrieben."
        }
        let previous = (storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? [])
            .sorted { $0.minutes < $1.minutes }
        guard await writeBasalProfile(entries) else {
            return "Die Pumpe hat das Basalprofil nicht übernommen. Die Datei bleibt unverändert."
        }
        var state = RheosStore.shared.loadDocument()
        state.lastProposedBasal = proposal.slots.map(\.proposed)
        if !previous.isEmpty {
            let oldRates = previous.map { NSDecimalNumber(decimal: $0.rate).doubleValue }
            let newRates = entries.map { NSDecimalNumber(decimal: $0.rate).doubleValue }
            state.changeLog = RheosChangeLog.appending(state.changeLog, RheosChangeRecord(
                id: UUID().uuidString,
                date: Date(),
                kind: "basalProfile",
                what: "Trio-Basalprofil",
                old: String(format: "%.2f U/Tag", Self.dailyUnits(minutes: previous.map(\.minutes), rates: oldRates)),
                new: String(format: "%.2f U/Tag", Self.dailyUnits(minutes: entries.map(\.minutes), rates: newRates)),
                reason: String(proposal.summary.prefix(400)),
                previousBasalMinutes: previous.map(\.minutes),
                previousBasalRates: oldRates,
                undoable: true
            ))
        }
        RheosStore.shared.saveDocument(state)
        return "Basalprofil übernommen. Trio kann es als Fallback ohne iPhone nutzen. Rheos gibt keinen Bolus."
    }

    /// Sends the schedule to the pump first and saves Trio's file only when the pump took it.
    /// Never while Handy-frei runs: the watch owns the pump link then.
    private func writeBasalProfile(_ entries: [BasalProfileEntry]) async -> Bool {
        guard !Self.handyFreiRunning, !entries.isEmpty, let storage = resolver.resolve(FileStorage.self) else { return false }
        if let pump = resolver.resolve(APSManager.self)?.pumpManager {
            let sync = entries.map { RepeatingScheduleValue(startTime: TimeInterval($0.minutes * 60), value: Double($0.rate)) }
            let saved: Bool = await withCheckedContinuation { continuation in
                pump.syncBasalRateSchedule(items: sync) { result in
                    if case .success = result {
                        continuation.resume(returning: true)
                    } else {
                        continuation.resume(returning: false)
                    }
                }
            }
            guard saved else { return false }
        }
        storage.save(entries, as: OpenAPS.Settings.basalProfile)
        return true
    }

    /// Units per day of a schedule given as start minutes and U/h.
    private static func dailyUnits(minutes: [Int], rates: [Double]) -> Double {
        guard !minutes.isEmpty, minutes.count == rates.count else { return 0 }
        var total = 0.0
        for index in minutes.indices {
            let start = minutes[index]
            let end = index + 1 < minutes.count ? minutes[index + 1] : 24 * 60
            total += rates[index] * Double(max(0, end - start)) / 60
        }
        return total
    }

    func learningNarrative() async -> (String, String) {
        let state = RheosStore.shared.loadDocument()
        let weekly = RheosCare.weeklyReport(
            glucose: RheosStore.shared.loadDataset().glucose,
            learned: state.decision?.reason ?? "",
            now: Date()
        )
        let local = RheosLearningReport.local(
            decisionReason: state.decision?.reason ?? "Noch keine Auswertung.",
            shadow: RheosCoreMLAdapter.statusLine(state.shadow),
            confidence: RheosLearningReport.confidence(samples: state.shadow.sampleCount, trained: state.shadow.trained)
        )
        let settings = RheosTrioSettingsReader.note(resolver: resolver)
        let activityLine = state.activity?.line ?? ""
        let lowHours = RheosNightLow.hours(
            from: RheosAnalysis.hourlyGlucose(RheosStore.shared.loadDataset().glucose, calendar: .current)
        )
        let lowNote = RheosNightLow.notice(lowHours) ?? ""
        let combined = local + "\n" + weekly + "\n" + settings + "\n" + activityLine + "\n" + lowNote
        let result = await weeklyProse(combined)
        return result
    }

    private func weeklyProse(_ local: String) async -> (String, String) {
        let prompt = "Formuliere knapp und ohne Bolus, ohne einzelne Glukosewerte: \(local)"
        if RheosCloudPolicy.allowsCloud() {
            let outcome = await RheosCloudChat.reply(prompt: prompt, resolver: resolver)
            if case let .success(text, model) = outcome {
                return (text, RheosCloudChat.sourceName(model: model))
            }
        }
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            do {
                let text = try await RheosFoundationChat.reply(prompt: prompt)
                return (text, "Apple Foundation Models, auf dem Gerät")
            } catch {
                return (local, "Lokale Auswertung")
            }
        }
        #endif
        return (local, "Lokale Auswertung")
    }

    func updateWake(samples: [RheosWakeSample], lastWake: Date?) {
        var state = RheosStore.shared.loadDocument()
        var wake = state.wake ?? RheosWakeState()
        let kind = RheosWake.classify(samples)
        if RheosWake.shouldAskAgain(previous: wake.pattern, current: kind) {
            wake.confirmed = false
        }
        if kind != .unclear { wake.pattern = kind.rawValue; wake.kind = kind.rawValue }
        wake.lastWake = lastWake ?? wake.lastWake
        state.wake = wake
        RheosStore.shared.saveDocument(state)
    }

    func answerUAM(kind: String, speech: String, suggestionID: String?) -> String {
        var state = RheosStore.shared.loadDocument()
        let prompt = RheosUAMPrompt(
            rise: state.openUAM?.rise ?? 0,
            started: state.openUAM?.started ?? Date(),
            mealID: state.openUAM?.mealID,
            mealDate: state.openUAM?.mealDate,
            text: speech
        )
        let interpreted = RheosUAMKind(rawValue: kind) ?? RheosUAM.interpret(speech)
        state.openUAM = nil
        state.uamAnsweredAt = Date()
        let text: String
        switch interpreted {
        case .newMeal:
            text = "Neue Mahlzeit. Bitte in Trio eintragen. Rheos legt keinen Eintrag an und gibt keinen Bolus."
        case .late:
            if let marked = RheosUAM.lateMark(prompt: prompt, now: Date(), calendar: .current) {
                state.lateDigestion.append(marked.mark)
                text = marked.note
            } else {
                text = "Keine passende frühere Mahlzeit. Nichts zugeordnet und kein Bolus."
            }
        case .other:
            text = "Stress, Krank oder Sensor notiert. Kein Preset und kein Bolus. SMB und UAM laufen weiter."
        case .speech:
            text = "Gesprochen notiert: \(speech). Kein neuer Eintrag und kein Bolus."
        }
        RheosStore.shared.saveDocument(state)
        RheosStore.shared.addAnnouncement(
            RheosAnnouncement(id: UUID().uuidString, date: Date(), kind: interpreted.rawValue, note: text)
        )
        dismissWatchSuggestion(id: suggestionID)
        return text
    }

    func confirmAbsorption(suggestionID: String? = nil) -> String {
        guard RheosModeStore.current == .scharf else {
            return "Schatten. Der kleinere Sofort-Anteil wäre nur protokolliert. Nichts ins Bolusfeld und kein Bolus."
        }
        var state = RheosStore.shared.loadDocument()
        state.absorptionShareConfirmed = true
        RheosStore.shared.saveDocument(state)
        dismissWatchSuggestion(id: suggestionID)
        return "Sofort-Anteil gemerkt. Im Bolusrechner kannst du ihn ins Feld legen. Rheos ändert den Trio-Prozentsatz nicht und gibt keinen Bolus."
    }

    func acknowledgeNight(suggestionID: String? = nil) -> String {
        var state = RheosStore.shared.loadDocument()
        state.nightCheckDay = RheosNightReview.dayKey(Date(), calendar: .current)
        RheosStore.shared.saveDocument(state)
        dismissWatchSuggestion(id: suggestionID)
        return "Nachtmuster gesehen. Das Basalprofil ändert sich erst, wenn du es extra übernimmst."
    }

    private func refreshOpenUAM(dataset: RheosDataset, now: Date) {
        var state = RheosStore.shared.loadDocument()
        let had = state.openUAM
        if let open = state.openUAM, now.timeIntervalSince(open.started) > 6 * 3600 {
            state.openUAM = nil
        }
        if state.openUAM == nil,
           let found = RheosUAM.detect(
               glucose: dataset.glucose,
               meals: dataset.meals,
               now: now,
               lastAsked: state.uamAnsweredAt,
               calendar: .current
           ) {
            state.openUAM = RheosOpenUAM(
                id: "uam-\(Int(now.timeIntervalSince1970))",
                started: now,
                rise: found.rise,
                mealID: found.mealID,
                mealDate: found.mealDate
            )
        }
        if state.openUAM != had {
            RheosStore.shared.saveDocument(state)
        }
    }

    func setWake(enabled: Bool? = nil, confirmed: Bool? = nil) {
        var state = RheosStore.shared.loadDocument()
        var wake = state.wake ?? RheosWakeState()
        if let enabled { wake.enabled = enabled }
        if let confirmed { wake.confirmed = confirmed }
        state.wake = wake
        RheosStore.shared.saveDocument(state)
    }

    private func recordHour(dataset: RheosDataset, decision: RheosProfileDecision, now: Date) {
        var reason = decision.reason
        if let activityLine = RheosStore.shared.loadDocument().activity?.line, !activityLine.isEmpty {
            reason += " " + activityLine
        }
        if let meal = dataset.meals.filter({ $0.date <= now && now.timeIntervalSince($0.date) <= 6 * 3600 }).max(by: { $0.date < $1.date }) {
            let trio = NSDecimalNumber(decimal: resolver.resolve(SettingsManager.self)?.settings.overrideFactor ?? 0.8).doubleValue
            let points = RheosAbsorption.points(
                meals: dataset.meals,
                glucose: dataset.glucose,
                late: RheosStore.shared.loadDocument().lateDigestion,
                calendar: .current
            )
            let share = RheosAbsorption.band(for: Calendar.current.component(.hour, from: meal.date), in: RheosAbsorption.bands(points))?.immediateShare ?? 1
            if let split = RheosAbsorptionShadow.split(
                meal: meal,
                insulin: dataset.insulin,
                trioPercent: trio,
                refinedPercent: trio * share
            ) {
                reason += " " + split.line
            }
        }
        let entry = RheosDecisionLog.entry(
            now: now,
            factors: decision.applied ? decision.factors : decision.learnedFactors,
            inputs: "IOB/Mahlzeiten/Uhrzeit, Autosens \(dataset.loopReading?.autosensRatio ?? 1)",
            reason: reason,
            autosensRatio: dataset.loopReading?.autosensRatio,
            applied: decision.applied
        )
        var state = RheosStore.shared.loadDocument()
        state.hourLog = RheosDecisionLog.appending(state.hourLog, entry)
        RheosStore.shared.saveDocument(state)
    }

    private func postUpkeep(dataset: RheosDataset, now: Date) {
        let lastExport = UserDefaults.standard.object(forKey: RheosUpkeep.exportKey) as? Date
        if let text = RheosUpkeep.exportReminder(lastExport: lastExport, hasData: !dataset.glucose.isEmpty, now: now) {
            let stampKey = "rheos.notify.export.shown"
            let shown = UserDefaults.standard.object(forKey: stampKey) as? Date
            if shown == nil || now.timeIntervalSince(shown ?? now) >= 14 * 86400 {
                UserDefaults.standard.set(now, forKey: stampKey)
                RheosCareNotifier.postPlain(id: "rheos.suggestion.export", body: text)
            }
        }
        let lastLoop = dataset.states.map(\.date).max()
        if let text = RheosUpkeep.loopWarning(lastLoop: lastLoop, now: now) {
            RheosCareNotifier.postPlain(id: "rheos.suggestion.loop", body: text)
        }
    }

    private var lastRefresh = Date.distantPast

    private func beginRefresh(force: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isRefreshing { return false }
        if !force, Date().timeIntervalSince(lastRefresh) < 25 * 60 { return false }
        isRefreshing = true
        lastRefresh = Date()
        return true
    }

    private func endRefresh() {
        lock.lock()
        defer { lock.unlock() }
        isRefreshing = false
    }

    private func storeWatchChat(reply: String, suggestions: [RheosChatSuggestion]) {
        lock.lock()
        defer { lock.unlock() }
        watchChatReply = reply
        chatSuggestions = suggestions
    }

    func watchSnapshot() -> RheosWatchSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let stored = RheosStore.shared.loadDocument()
        let sport = RheosSportLearning.learn(
            workouts: stored.dataset.workouts,
            glucose: stored.dataset.glucose,
            now: Date(),
            calendar: .current
        )
        let night = RheosNightReview.check(glucose: stored.dataset.glucose, now: Date(), calendar: .current)
        let prompts = RheosPromptLines.lines(openUAM: stored.openUAM, sport: sport, night: night)
        let rest = RheosWatchCatalog.lines(care: careReport, chat: chatSuggestions)
        let today = stored.dataset.wearableDays.first { Calendar.current.isDateInToday($0.day) }
        return RheosWatchSnapshot(
            mode: RheosModeStore.current.rawValue,
            suggestions: Array((prompts + rest).prefix(8)),
            chatReply: watchChatReply,
            recovery: RheosWatchRecovery.make(day: today, illness: illness)
        )
    }

    /// Today's illness early warning for the chat. A question only: it never doses, and it never
    /// starts the „Krank“ override by itself.
    func illnessWarning() -> RheosIllness.Warning? {
        lock.lock()
        defer { lock.unlock() }
        return illness
    }

    private func storeIllness(_ warning: RheosIllness.Warning?) {
        lock.lock()
        defer { lock.unlock() }
        illness = warning
    }

    func replaceCare(_ care: RheosCareReport) {
        lock.lock()
        careReport = care
        lock.unlock()
    }

    func dismissWatchSuggestion(id: String?) {
        guard let id, !id.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        switch id {
        case "care-patch": careReport?.patchCheck = nil
        case "care-hypo": careReport?.hypoSuggestion = nil
        case "care-alcohol": careReport?.alcohol = nil
        default: chatSuggestions.removeAll { $0.id == id }
        }
    }

    private func announcementText(kind: String) -> String {
        switch kind {
        case "alcohol":
            return "Alkohol notiert. Rheos kann ein späteres Hypo-Risiko erwähnen. Kein Temp Target und kein Bolus."
        case "stress":
            return "Stress notiert. Kein Preset, kein Temp Target und kein Bolus."
        case "uam-meal":
            return "Neue Mahlzeit. Bitte in Trio eintragen. Rheos legt keinen Eintrag an und gibt keinen Bolus."
        case "uam-late":
            return "Späte Verdauung der früheren Mahlzeit. Kein neuer Eintrag und kein Extra-Bolus."
        case "uam-other":
            return "Stress, Krank oder Sensor notiert. Kein Preset und kein Bolus."
        case "uam-speech":
            return "Gesprochen notiert. Kein neuer Eintrag und kein Bolus."
        case "absorption":
            return "Sofort-Anteil gemerkt. Er landet nur im Bolusfeld, wenn du ihn dort tippst."
        case "night":
            return "Nachtmuster gesehen. Das Basalprofil ändert sich erst mit dem nächsten Tipp."
        case "snack":
            return "Snack notiert: kleine Kohlenhydrate, beobachten. Kein Bolus."
        case "note":
            return "Hinweis gesehen. Kein Bolus."
        case "meal":
            return RheosContextInference.suggestion(forAnnouncement: "meal")
        default:
            let mode = RheosContextMode(rawValue: kind) ?? .sport
            let effect = RheosApplicationPoint.effect(of: .contextMode(mode))
            if case let .suggestion(suggestion) = effect {
                return suggestion
            }
            return RheosContextInference.suggestion(forAnnouncement: kind)
        }
    }

    /// Records where the new Medtrum patch sits. Does not change insulin.
    func recordPatchSite(_ place: String) {
        let trimmed = place.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        RheosStore.shared.addPatchSite(RheosPatchSite(id: UUID().uuidString, place: trimmed, started: Date()))
    }

    /// Records that the user saw a meal outcome. Does not deliver insulin.
    func acknowledgeMeal(id: String) {
        let effect = RheosApplicationPoint.effect(of: .mealObservation(id: id))
        guard effect == .none else { return }
        let store = RheosStore.shared
        var dataset = store.loadDataset()
        guard let index = dataset.meals.firstIndex(where: { $0.id == id }) else { return }
        dataset.meals[index].acknowledged = true
        store.saveDataset(dataset)
        noteConfirmation("Mahlzeit \(id) zur Kenntnis genommen. Kein Bolus.")
    }

    func saveBody(_ inputs: RheosBodyInputs) {
        let store = RheosStore.shared
        var dataset = store.loadDataset()
        let marked = RheosBodyRecord.markingManual(inputs)
        let now = Date()
        dataset.body = marked
        dataset.bodyHistory = RheosBodyRecord.appending(dataset.bodyHistory, inputs: marked, source: "manual", now: now)
        store.saveDataset(dataset, now: now)
    }

    /// Reads Health body measurements and keeps fields the user already typed.
    func importBodyFromHealth() async -> String {
        guard let healthStore = resolver.resolve(HKHealthStore.self) else {
            return "Apple Health ist hier nicht verfügbar."
        }
        await RheosHealthReader.requestReadAccess(store: healthStore)
        let measured = await RheosHealthReader.readBody(store: healthStore)
        let store = RheosStore.shared
        var dataset = store.loadDataset()
        let merged = RheosBodyRecord.merging(current: dataset.body, health: measured)
        if RheosBodyRecord.sameMeasurements(merged, dataset.body) {
            return "Health hat keine neuen Werte, oder die Felder sind manuell gesetzt."
        }
        let now = Date()
        dataset.body = merged
        dataset.bodyHistory = RheosBodyRecord.appending(dataset.bodyHistory, inputs: merged, source: "health", now: now)
        store.saveDataset(dataset, now: now)
        return "Health-Werte übernommen. Manuell gesetzte Felder bleiben. Nichts wird als Insulin übernommen."
    }

    func saveBounds(_ bounds: RheosBounds) {
        RheosStore.shared.saveBounds(bounds)
    }

    func exportFiles() throws -> [URL] {
        try RheosStore.shared.exportFiles()
    }

    /// Restores dataset, bounds, the learned factors and the decision.
    /// The file is kept when it cannot be read; the current state stays.
    func importArchive(from url: URL) throws {
        try RheosStore.shared.importArchive(from: url)
    }

    private func autosensMin() -> Double {
        guard let value = resolver.resolve(SettingsManager.self)?.preferences.autosensMin else {
            return RheosReference.defaultMinimumMultiplier
        }
        return NSDecimalNumber(decimal: value).doubleValue
    }

    private func autosensMax() -> Double {
        guard let value = resolver.resolve(SettingsManager.self)?.preferences.autosensMax else {
            return RheosReference.defaultMaximumMultiplier
        }
        return NSDecimalNumber(decimal: value).doubleValue
    }

    private func noteConfirmation(_ reason: String) {
        let hour = Calendar.current.component(.hour, from: Date())
        RheosStore.shared.appendApplication(
            RheosApplicationLog(
                date: Date(),
                applied: false,
                code: .shadow,
                reason: reason,
                hour: hour,
                basal: 1,
                isf: 1,
                carbRatio: 1,
                bandMinimum: RheosReference.defaultMinimumMultiplier,
                bandMaximum: RheosReference.defaultMaximumMultiplier
            )
        )
    }
}
