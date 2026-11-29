import Foundation

enum RheosLearner {
    /// Fits hourly ISF, carb-ratio and basal multipliers and decides whether Scharf may apply them.
    ///
    /// The fit is a descriptive hourly median, not a machine-learning model. Walk-forward
    /// holds out the latest days. Application steps at most `maxDailyChange` once per calendar day
    /// and stays inside the intersection of the Rheos band and Trio's autosens window.
    static func evaluate(
        dataset: RheosDataset,
        mode: RheosMode,
        bounds: RheosBounds,
        previous: RheosAppliedState?,
        autosensMin: Double = RheosReference.defaultMinimumMultiplier,
        autosensMax: Double = RheosReference.defaultMaximumMultiplier,
        targets: RheosTargetSchedule = .flat(RheosReference.missingTargetFallbackMgdl),
        scharfSince: Date? = nil,
        acceptedSignals: [String] = [],
        dynamicISFOn: Bool = false,
        wake: RheosWakeState? = nil,
        sites: [RheosPatchSite] = [],
        lateDigestion: [RheosLateDigestion] = [],
        scheduledBasal: [Double] = [],
        coreFit: RheosCoreFit? = nil,
        resistance: RheosResistance? = nil,
        now: Date,
        calendar: Calendar = .current
    ) -> RheosProfileDecision {
        let limits = bounds.sanitized()
        let currentHour = calendar.component(.hour, from: now)
        let band = limits.effectiveRange(autosensMin: autosensMin, autosensMax: autosensMax)
        guard targets.isComplete else {
            let walk = RheosWalkForwardResult(
                passed: false,
                modelMAE: nil,
                baselineMAE: nil,
                dayCount: 0,
                sampleCount: dataset.glucose.count,
                reason: "Kein Glukose-Zielplan aus Trio. Rheos setzt keinen eigenen Zielwert."
            )
            return decision(
                mode: mode,
                code: mode == .scharf ? .fallbackInsufficientData : (mode == .aus ? .off : .shadow),
                applied: false,
                reason: walk.reason,
                factors: .identity,
                learned: .identity,
                walk: walk,
                band: band,
                now: now
            )
        }
        // Base learning leaves override periods and four hours after each out (`RheosOverrideLearning`).
        let learningSet = RheosOverrideLearning.baseLearningSet(
            RheosDataQuality.excludingUnusable(dataset, sites: sites, calendar: calendar, now: now),
            now: now
        )
        let prior = RheosBodyPrior.strength(for: learningSet.body)
        let fitted = estimate(
            dataset: learningSet,
            targets: targets,
            band: band,
            acceptedSignals: acceptedSignals,
            scheduledBasal: scheduledBasal,
            coreFit: coreFit,
            calendar: calendar
        )
        let learned = RheosDynamicISF.neutralize(fitted, dynamicISFOn: dynamicISFOn)
        let walk = walkForward(
            dataset: learningSet,
            targets: targets,
            bounds: limits,
            priorStrength: prior,
            calendar: calendar
        )

        if mode == .aus {
            return decision(
                mode: mode,
                code: .off,
                applied: false,
                reason: "Rheos ist aus. Trio rechnet unverändert.",
                factors: .identity,
                learned: learned,
                walk: walk,
                band: band,
                fittedISF: fitted.isf,
                now: now
            )
        }

        let noRoom = abs(band.lowerBound - 1) < 0.000_000_1 && abs(band.upperBound - 1) < 0.000_000_1
        if mode == .scharf, noRoom {
            return decision(
                mode: mode,
                code: .fallbackWalkForward,
                applied: false,
                reason: "Rückfall auf Trio. Die Autosens-Grenzen lassen Rheos keinen Spielraum (Band 1–1). SMB und UAM bleiben, wie Trio sie eingestellt hat.",
                factors: .identity,
                learned: learned.clamped(to: band),
                walk: walk,
                band: band,
                fittedISF: fitted.isf,
                now: now
            )
        }

        guard mode == .scharf, walk.passed else {
            let code: RheosDecisionCode = mode == .scharf
                ? (walk.modelMAE == nil ? .fallbackInsufficientData : .fallbackWalkForward)
                : .shadow
            let reason: String
            if mode == .schatten {
                reason = walk.passed
                    ? "Schattenmodus. Das Stundenmodell hat die Prüfung bestanden und wird nicht angewendet."
                    : "Schattenmodus. \(walk.reason) Keine Wirkung auf Insulin."
            } else {
                reason = "Rückfall auf Trio. \(walk.reason) SMB und UAM laufen mit dem unveränderten Profil."
            }
            let wakePreview = RheosWake.window(
                factors: learned,
                minutesSinceWake: RheosWake.minutesSinceWake(now: now, wake: wake?.lastWake),
                currentHour: currentHour,
                kind: RheosWakeKind(rawValue: wake?.kind ?? "") ?? .unclear,
                enabled: wake?.enabled ?? false,
                confirmed: wake?.confirmed ?? false,
                modeIsScharf: false,
                band: band
            )
            let caution = RheosNightCaution.dampen(
                .identity,
                now: now,
                marks: lateDigestion,
                modeIsScharf: false,
                calendar: calendar
            )
            let lowNote = RheosNightLow.notice(
                RheosNightLow.hours(from: RheosAnalysis.hourlyGlucose(learningSet.glucose, calendar: calendar))
            ).map { " \($0)" } ?? ""
            let shadowReason = reason + wakePreview.line + caution.line + lowNote
            return decision(
                mode: mode,
                code: code,
                applied: false,
                reason: shadowReason,
                factors: .identity,
                learned: learned,
                walk: walk,
                band: band,
                fittedISF: fitted.isf,
                now: now
            )
        }

        // Recovery moves today's need only after the user accepted the signal, and only with a
        // learned, consistent effect. Otherwise the two fixed rules stay as they were.
        let recovery = acceptedSignals.contains(RheosRecovery.signalName)
            ? RheosRecovery.effect(dataset: dataset, scheduledBasal: scheduledBasal, calendar: calendar)
            : nil
        let contexts = RheosContextInference.infer(dataset: dataset, targets: targets, recovery: recovery, now: now, calendar: calendar)
        let need = RheosContextInference.insulinNeedByHour(contexts, maxNudge: limits.maxContextNudge, now: now, calendar: calendar)
        // The stored vector is the slow glucose model only. Context is applied
        // on top for this loop and is not written back into that vector, so a
        // workout cannot be multiplied twice.
        // The base model holds still while an override runs (the preset carries that need) and
        // while several signals point to an illness. It does not step toward the new fit then.
        let activeOverride = RheosOverrideLearning.activeOverride(dataset.adjustments, now: now)
        let illnessLikely = resistance?.likely == true
        let slow: RheosHourlyFactors
        if activeOverride != nil || illnessLikely {
            slow = (previous?.factors ?? .identity).clamped(to: band)
        } else if let previous, calendar.isDate(previous.appliedAt, inSameDayAs: now) {
            slow = previous.factors.clamped(to: band)
        } else {
            slow = learned.stepped(
                from: previous?.factors ?? .identity,
                maxStep: RheosRamp.maxStep(now: now, scharfSince: scharfSince, bounds: limits, calendar: calendar),
                band: band
            )
        }
        // A running preset already is today's context; a context nudge on top would count it twice.
        let combined = activeOverride == nil
            ? RheosContextInference.combine(slow: slow, insulinNeed: need, band: band)
            : slow
        var delivered = RheosDynamicISF.neutralize(combined, dynamicISFOn: dynamicISFOn)
        let wakeResult = RheosWake.window(
            factors: delivered,
            minutesSinceWake: RheosWake.minutesSinceWake(now: now, wake: wake?.lastWake),
            currentHour: currentHour,
            kind: RheosWakeKind(rawValue: wake?.kind ?? "") ?? .unclear,
            enabled: wake?.enabled ?? false,
            confirmed: wake?.confirmed ?? false,
            modeIsScharf: true,
            band: band
        )
        if wakeResult.apply { delivered = wakeResult.factors }
        let caution = RheosNightCaution.dampen(
            delivered,
            now: now,
            marks: lateDigestion,
            modeIsScharf: true,
            calendar: calendar
        )
        if caution.apply { delivered = caution.factors }
        let lowHours = RheosNightLow.hours(from: RheosAnalysis.hourlyGlucose(learningSet.glucose, calendar: calendar))
        if !lowHours.isEmpty {
            delivered = RheosNightLow.protect(delivered, hours: Set(lowHours))
        }
        let lowNote = lowHours.isEmpty
            ? ""
            : " Stunden mit Median unter 70: Basal nicht erhöht, ISF nicht gesenkt."
        let contextNote = contexts.isEmpty
            ? ""
            : " Kontext aus Daten: \(contexts.map(\.title).joined(separator: ", "))."
        let dynamicNote = dynamicISFOn ? " Dynamic ISF ist an, der Rheos-ISF-Faktor bleibt 1." : ""
        // The profile hook takes out what autosens / Dynamic ISF already cover (`RheosDoubleCount`).
        let covered = RheosDoubleCount.coveredShare(delivered, autosensRatio: dataset.loopReading?.autosensRatio, band: band)
        let doubleNote = covered >= 0.05
            ? String(format: " Autosens deckt %.0f %% dieser Änderung schon ab; Rheos zieht das ab, damit nichts doppelt zählt.", covered * 100)
            : ""
        let freezeNote: String
        if let activeOverride {
            freezeNote = " Override „\(activeOverride.name)“ läuft: Basismodell eingefroren, das Preset lernt getrennt."
        } else if illnessLikely {
            freezeNote = " Mögliche Krankheit: Basismodell eingefroren."
        } else {
            freezeNote = ""
        }
        return decision(
            mode: mode,
            code: .applied,
            applied: true,
            reason: "Scharf. Stundenfaktoren für ISF, KH-Faktor und Basal, Band \(format(band.lowerBound))–\(format(band.upperBound)), höchstens \(format(limits.maxDailyChange)) pro Tag für das Stundenmodell. SMB und UAM bleiben an.\(freezeNote)\(contextNote)\(bodyNote(dataset))\(dynamicNote)\(wakeResult.line)\(caution.line)\(doubleNote)\(lowNote)",
            factors: delivered,
            slowFactors: slow,
            learned: learned,
            walk: walk,
            band: band,
            fittedISF: fitted.isf,
            now: now
        )
    }

    static func estimate(
        dataset: RheosDataset,
        targets: RheosTargetSchedule,
        band: ClosedRange<Double>,
        acceptedSignals: [String] = [],
        scheduledBasal: [Double] = [],
        coreFit: RheosCoreFit? = nil,
        calendar: Calendar
    ) -> RheosHourlyFactors {
        let observations = RheosFit.observations(dataset: dataset, targets: targets, calendar: calendar)
        var model = RheosFit.fit(
            observations: observations,
            band: band,
            priorStrength: RheosBodyPrior.strength(for: dataset.body)
        )
        // A refresh trains the core model once and passes it in; training it here a second
        // time was the heaviest part of every refresh.
        let core = coreFit ?? RheosCoreModel.fit(
            dataset: dataset,
            targets: targets,
            band: band,
            acceptedSignals: acceptedSignals,
            calendar: calendar
        )
        if core.trained {
            model.factors.basal = core.factors.basal
            model.factors.isf = core.factors.isf
        }
        model.factors.carbRatio = RheosFit.carbRatioFactors(dataset: dataset, targets: targets, band: band, calendar: calendar)
        // In a closed loop the pump's delivery is the stronger basal signal. Where it is consistent,
        // it replaces the glucose-level estimate for that hour.
        let delivered = RheosDeliveredBasal.factors(dataset: dataset, scheduledBasal: scheduledBasal, calendar: calendar)
        for hour in 0 ..< 24 {
            if let value = delivered[hour] {
                model.factors.basal[hour] = min(max(value, band.lowerBound), band.upperBound)
            }
        }
        return model.factors
    }

    static func walkForward(
        dataset: RheosDataset,
        targets: RheosTargetSchedule,
        bounds: RheosBounds,
        priorStrength: Double = RheosBodyPrior.plain,
        calendar: Calendar
    ) -> RheosWalkForwardResult {
        let limits = bounds.sanitized()
        let observations = RheosFit.observations(dataset: dataset, targets: targets, calendar: calendar)
        let days = Array(Set(observations.map(\.day))).sorted()
        if days.count < limits.minimumDays || observations.count < limits.minimumGlucoseSamples {
            return RheosWalkForwardResult(
                passed: false,
                modelMAE: nil,
                baselineMAE: nil,
                dayCount: days.count,
                sampleCount: observations.count,
                reason: "Zu wenig Daten: \(days.count) Tage und \(observations.count) Werte. Gebraucht werden mindestens \(limits.minimumDays) Tage und \(limits.minimumGlucoseSamples) Werte."
            )
        }
        let testCount = RheosReference.walkForwardTestDays
        guard days.count > testCount else {
            return RheosWalkForwardResult(
                passed: false,
                modelMAE: nil,
                baselineMAE: nil,
                dayCount: days.count,
                sampleCount: observations.count,
                reason: "Nicht genug Tage für eine zeitlich getrennte Prüfung."
            )
        }
        let testDays = Set(days.suffix(testCount))
        let train = observations.filter { !testDays.contains($0.day) }
        let test = observations.filter { testDays.contains($0.day) }
        guard let trainGlobal = RheosStats.median(train.map(\.glucose)), !test.isEmpty else {
            return RheosWalkForwardResult(
                passed: false,
                modelMAE: nil,
                baselineMAE: nil,
                dayCount: days.count,
                sampleCount: observations.count,
                reason: "Die Prüfung konnte nicht gerechnet werden."
            )
        }
        let trained = RheosFit.fit(observations: train, band: 0.7 ... 1.2, priorStrength: priorStrength)
        let modelErrors = test.map { abs($0.glucose - RheosFit.predict($0, model: trained)) }
        let baselineErrors = test.map { abs($0.glucose - trainGlobal) }
        let modelMAE = RheosStats.mean(modelErrors) ?? 0
        let baselineMAE = RheosStats.mean(baselineErrors) ?? 0
        let passed = modelMAE <= baselineMAE * (1 - limits.minimumImprovement)
        let reason = passed
            ? "Walk-forward bestanden. Modellfehler \(format(modelMAE)) mg/dL, einfacher Mittelwert \(format(baselineMAE)) mg/dL. IOB-Steigung \(format(trained.iobSlope)), KH-Steigung \(format(trained.carbSlope))."
            : "Walk-forward nicht bestanden. Modellfehler \(format(modelMAE)) mg/dL gegen \(format(baselineMAE)) mg/dL beim einfachen Mittelwert. Kein Profilfaktor."
        return RheosWalkForwardResult(
            passed: passed,
            modelMAE: modelMAE,
            baselineMAE: baselineMAE,
            dayCount: days.count,
            sampleCount: observations.count,
            reason: reason
        )
    }

    private static func decision(
        mode: RheosMode,
        code: RheosDecisionCode,
        applied: Bool,
        reason: String,
        factors: RheosHourlyFactors,
        slowFactors: RheosHourlyFactors? = nil,
        learned: RheosHourlyFactors,
        walk: RheosWalkForwardResult,
        band: ClosedRange<Double>,
        fittedISF: [Double]? = nil,
        now: Date
    ) -> RheosProfileDecision {
        RheosProfileDecision(
            mode: mode,
            code: code,
            applied: applied,
            reason: reason,
            factors: factors,
            slowFactors: slowFactors,
            learnedFactors: learned,
            walkForward: walk,
            evaluatedAt: now,
            bandMinimum: band.lowerBound,
            bandMaximum: band.upperBound,
            fittedISF: fittedISF
        )
    }

    private static func bodyNote(_ dataset: RheosDataset) -> String {
        guard dataset.body.weightKg != nil else { return "" }
        return " Körperdaten sind ein vorsichtigerer Prior und ein Entwurf für das Team, keine angewendete Insulinzahl."
    }

    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }

}

enum RheosReportBuilder {
    static func build(
        dataset: RheosDataset,
        mode: RheosMode,
        bounds: RheosBounds,
        previous: RheosAppliedState?,
        autosensMin: Double,
        autosensMax: Double,
        targets: RheosTargetSchedule = .flat(RheosReference.missingTargetFallbackMgdl),
        scharfSince: Date? = nil,
        now: Date,
        calendar: Calendar = .current
    ) -> RheosReport {
        RheosReport(
            stability: RheosAnalysis.stability(glucose: dataset.glucose),
            hourly: RheosAnalysis.hourlyGlucose(dataset.glucose, calendar: calendar),
            dawn: RheosAnalysis.dawn(dataset: dataset, calendar: calendar),
            meals: RheosAnalysis.mealOutcomes(dataset: dataset, calendar: calendar),
            decision: RheosLearner.evaluate(
                dataset: dataset,
                mode: mode,
                bounds: bounds,
                previous: previous,
                autosensMin: autosensMin,
                autosensMax: autosensMax,
                targets: targets,
                scharfSince: scharfSince,
                now: now,
                calendar: calendar
            ),
            contexts: RheosContextInference.infer(dataset: dataset, targets: targets, now: now, calendar: calendar),
            mealPresets: RheosFit.mealPresets(dataset: dataset, calendar: calendar),
            proposals: RheosAnalysis.contextProposals(dataset: dataset, now: now, calendar: calendar),
            signals: RheosAnalysis.signalRelevance(dataset: dataset, calendar: calendar),
            body: RheosAnalysis.bodyDraft(dataset.body)
        )
    }
}

enum RheosChatStub {
    /// Local reply from the logged report. This type has no network client.
    static func reply(question: String, report: RheosReport, settingsNote: String = "") -> String {
        let asked = question.lowercased()
        var lines = [
            "Lokale Antwort aus dem Rheos-Protokoll. Es wird kein Netzwerk-Modell aufgerufen. Das ist keine Therapieanweisung."
        ]
        if asked.contains("4") || asked.contains("nacht") || asked.contains("morgen") || asked.contains("dawn") {
            lines.append(report.dawn.summary)
        }
        if asked.isEmpty || asked.contains("bereich") || asked.contains("tir") || asked.contains("stabil") {
            lines.append(report.stability.summary)
        }
        if asked.contains("isf") || asked.contains("basal") || asked.contains("faktor") || asked.contains("scharf") {
            lines.append(report.decision.reason)
        }
        if !settingsNote.isEmpty,
           asked.contains("einstell") || asked.contains("smb") || asked.contains("iob") || asked.contains("prozent")
           || asked.contains("ziel") || asked.contains("autosens") || asked.contains("uam")
           || asked.contains("schritt") || asked.contains("puls") || asked.contains("schlaf") {
            lines.append(settingsNote)
        }
        if lines.count == 1 {
            lines.append("Ich kann die geloggten Muster beschreiben: Zeit im Bereich, Stundenmediane, späte Mahlzeiten und ob die Walk-forward-Prüfung bestanden ist.")
        }
        lines.append("Fragen zur Dosis gehören zu deinem Team. Rheos gibt selbst keinen Bolus.")
        return lines.joined(separator: "\n\n")
    }
}

/// Overrides and the base model. While a preset runs, and for four hours after it, glucose and
/// meals are not the person's ordinary days, so the base model does not learn from them, and it
/// holds still while an override is active. Each preset is learned on its own
/// (`RheosPresetLearning`).
enum RheosOverrideLearning {
    static let washout: TimeInterval = 4 * 3600

    /// Each override from its start to four hours after its end.
    static func windows(_ adjustments: [RheosAdjustmentInterval], now: Date) -> [(start: Date, end: Date)] {
        adjustments.filter(\.isOverride).map { interval -> (start: Date, end: Date) in
            (start: interval.start, end: interval.effectiveEnd(now: now).addingTimeInterval(washout))
        }
    }

    static func activeOverride(_ adjustments: [RheosAdjustmentInterval], now: Date) -> RheosAdjustmentInterval? {
        adjustments.filter { $0.isOverride && $0.isActive(at: now) }.max { $0.start < $1.start }
    }

    static func isExcluded(_ date: Date, _ windows: [(start: Date, end: Date)]) -> Bool {
        windows.contains { date >= $0.start && date < $0.end }
    }

    /// The dataset the base model learns from: override periods plus washout left out.
    static func baseLearningSet(_ dataset: RheosDataset, now: Date) -> RheosDataset {
        let blocked = windows(dataset.adjustments, now: now)
        guard !blocked.isEmpty else { return dataset }
        var copy = dataset
        copy.glucose = dataset.glucose.filter { !isExcluded($0.date, blocked) }
        copy.meals = dataset.meals.filter { !isExcluded($0.date, blocked) }
        return copy
    }
}

/// Automatic insulin (scheduled basal where no temp basal ran, temp basals, SMBs) in a time window.
enum RheosInsulinWindow {
    struct Span {
        var start: Date
        var end: Date
        var rate: Double
    }

    /// Temp basals as spans; a newer temp ends the one before it, as on the pump.
    static func tempSpans(_ insulin: [RheosInsulinEvent]) -> [Span] {
        let temps = insulin
            .filter { $0.kind == "tempBasal" && $0.rate != nil && ($0.minutes ?? 0) > 0 }
            .sorted { $0.date < $1.date }
        var spans: [Span] = []
        for (index, temp) in temps.enumerated() {
            var end = temp.date.addingTimeInterval((temp.minutes ?? 0) * 60)
            if index + 1 < temps.count { end = min(end, temps[index + 1].date) }
            if end > temp.date { spans.append(Span(start: temp.date, end: end, rate: max(0, temp.rate ?? 0))) }
        }
        return spans
    }

    /// Calls `body` for each clock-hour slice of the window with the slice's clock hour, length in
    /// hours and automatic insulin (SMBs are added by the caller).
    static func slices(
        start: Date,
        end: Date,
        spans: [Span],
        scheduledBasal: [Double],
        calendar: Calendar,
        _ body: (_ hour: Int, _ hours: Double, _ units: Double) -> Void
    ) {
        var cursor = start
        while cursor < end {
            let hourStart = calendar.dateInterval(of: .hour, for: cursor)?.start ?? cursor
            let sliceEnd = min(end, hourStart.addingTimeInterval(3600))
            guard sliceEnd > cursor else { break }
            var covered: TimeInterval = 0
            var units = 0.0
            for span in spans where span.start < sliceEnd && span.end > cursor {
                let overlap = min(span.end, sliceEnd).timeIntervalSince(max(span.start, cursor))
                if overlap > 0 {
                    covered += overlap
                    units += span.rate * overlap / 3600
                }
            }
            let hour = calendar.component(.hour, from: cursor)
            if scheduledBasal.count == 24 {
                units += scheduledBasal[hour] * max(0, sliceEnd.timeIntervalSince(cursor) - covered) / 3600
            }
            body(hour, sliceEnd.timeIntervalSince(cursor) / 3600, units)
            cursor = sliceEnd
        }
    }

    static func smbUnits(_ insulin: [RheosInsulinEvent], start: Date, end: Date) -> Double {
        insulin.filter { $0.kind == "smb" && $0.date >= start && $0.date < end }.map(\.units).reduce(0, +)
    }

    /// Usual automatic insulin per clock hour (U/h, median) over ordinary hours: inside
    /// `from ..< to`, outside `excluded`, and with a running sensor (at least six readings).
    static func usualByHour(
        dataset: RheosDataset,
        spans: [Span],
        scheduledBasal: [Double],
        excluded: [(start: Date, end: Date)],
        from: Date,
        to: Date,
        calendar: Calendar
    ) -> [Int: Double] {
        var readings: [Date: Int] = [:]
        for point in dataset.glucose where point.mgdl > 0 && point.date >= from && point.date < to {
            if let key = calendar.dateInterval(of: .hour, for: point.date)?.start {
                readings[key, default: 0] += 1
            }
        }
        let relevant = spans.filter { $0.end > from && $0.start < to }
        var byHour: [Int: [Double]] = [:]
        for (hourStart, count) in readings where count >= 6 {
            let hourEnd = hourStart.addingTimeInterval(3600)
            guard !excluded.contains(where: { $0.start < hourEnd && $0.end > hourStart }) else { continue }
            var units = smbUnits(dataset.insulin, start: hourStart, end: hourEnd)
            slices(start: hourStart, end: hourEnd, spans: relevant, scheduledBasal: scheduledBasal, calendar: calendar) { _, _, value in
                units += value
            }
            byHour[calendar.component(.hour, from: hourStart), default: []].append(units)
        }
        var result: [Int: Double] = [:]
        for (hour, values) in byHour where values.count >= 3 {
            result[hour] = RheosStats.median(values)
        }
        return result
    }

    /// Actual automatic insulin of the window against the usual amount for the same clock hours.
    /// Nil when too little of the window has a usual value.
    static func needRatio(
        dataset: RheosDataset,
        spans: [Span],
        usual: [Int: Double],
        scheduledBasal: [Double],
        start: Date,
        end: Date,
        calendar: Calendar
    ) -> (actual: Double, expected: Double)? {
        var actual = 0.0
        var expected = 0.0
        var counted = 0.0
        var total = 0.0
        slices(start: start, end: end, spans: spans, scheduledBasal: scheduledBasal, calendar: calendar) { hour, hours, units in
            total += hours
            guard let perHour = usual[hour] else { return }
            actual += units
            expected += perHour * hours
            counted += hours
        }
        actual += smbUnits(dataset.insulin, start: start, end: end) * (total > 0 ? counted / total : 0)
        guard total > 0, counted / total >= 0.5, expected > 0.05 else { return nil }
        return (actual, expected)
    }
}

/// Outcome stats per preset, from the stored runs: time in range, lows, mean glucose and the
/// insulin need against ordinary days. Presets with the same meaning („Sport“, „Wandern“) share
/// one entry. Rows no longer in the 45-day data keep their last numbers.
enum RheosPresetLearning {
    static func key(for name: String) -> String {
        RheosPresetMeaning.concept(of: name)?.rawValue ?? RheosPresetMeaning.fold(name)
    }

    static func outcomes(
        dataset: RheosDataset,
        scheduledBasal: [Double],
        previous: [RheosPresetOutcome]?,
        now: Date,
        calendar: Calendar
    ) -> [RheosPresetOutcome] {
        // An active row and its later run entry can both be in the data; one run per start.
        var runs: [RheosAdjustmentInterval] = []
        for interval in dataset.adjustments.filter(\.isOverride).sorted(by: { $0.start < $1.start }) {
            let end = interval.effectiveEnd(now: now)
            guard end.timeIntervalSince(interval.start) >= 15 * 60 else { continue }
            if let last = runs.last,
               abs(last.start.timeIntervalSince(interval.start)) <= 120,
               key(for: last.name) == key(for: interval.name) { continue }
            runs.append(interval)
        }
        var result: [String: RheosPresetOutcome] = [:]
        for old in previous ?? [] { result[old.key] = old }
        guard !runs.isEmpty else { return Array(result.values).sorted { $0.key < $1.key } }

        let spans = RheosInsulinWindow.tempSpans(dataset.insulin)
        let excluded = RheosOverrideLearning.windows(dataset.adjustments, now: now)
        let usual = RheosInsulinWindow.usualByHour(
            dataset: dataset,
            spans: spans,
            scheduledBasal: scheduledBasal,
            excluded: excluded,
            from: now.addingTimeInterval(-15 * 86400),
            to: now,
            calendar: calendar
        )
        let glucose = dataset.glucose.filter { $0.mgdl > 0 }.sorted { $0.date < $1.date }
        for (groupKey, group) in Dictionary(grouping: runs, by: { key(for: $0.name) }) {
            var values: [Double] = []
            var lows = 0
            var hours = 0.0
            var allInsulin = 0.0
            var actual = 0.0
            var expected = 0.0
            for run in group {
                let end = run.effectiveEnd(now: now)
                hours += end.timeIntervalSince(run.start) / 3600
                var previousPoint: RheosGlucosePoint?
                for point in glucose where point.date >= run.start && point.date < end {
                    values.append(point.mgdl)
                    if point.mgdl < 70 {
                        let fresh = previousPoint.map { $0.mgdl >= 70 || point.date.timeIntervalSince($0.date) > 30 * 60 } ?? true
                        if fresh { lows += 1 }
                    }
                    previousPoint = point
                }
                var automatic = RheosInsulinWindow.smbUnits(dataset.insulin, start: run.start, end: end)
                RheosInsulinWindow.slices(start: run.start, end: end, spans: spans, scheduledBasal: scheduledBasal, calendar: calendar) { _, _, units in
                    automatic += units
                }
                let boluses = dataset.insulin.filter { $0.kind == "bolus" && $0.date >= run.start && $0.date < end }
                allInsulin += automatic + boluses.map(\.units).reduce(0, +)
                if let need = RheosInsulinWindow.needRatio(
                    dataset: dataset,
                    spans: spans,
                    usual: usual,
                    scheduledBasal: scheduledBasal,
                    start: run.start,
                    end: end,
                    calendar: calendar
                ) {
                    actual += need.actual
                    expected += need.expected
                }
            }
            let count = Double(values.count)
            result[groupKey] = RheosPresetOutcome(
                key: groupKey,
                name: group.last?.name ?? groupKey,
                runs: group.count,
                hours: hours,
                timeInRange: count > 0 ? Double(values.filter { $0 >= 70 && $0 <= 180 }.count) / count * 100 : nil,
                lowPercent: count > 0 ? Double(values.filter { $0 < 70 }.count) / count * 100 : nil,
                lows: lows,
                meanGlucose: RheosStats.mean(values),
                insulinPerHour: hours > 0 ? allInsulin / hours : nil,
                insulinNeedRatio: expected > 0.05 ? actual / expected : nil,
                updatedAt: now
            )
        }
        return Array(result.values).sorted { $0.key < $1.key }
    }

    static func line(_ outcome: RheosPresetOutcome) -> String {
        func percent(_ value: Double?) -> String {
            value.map { String(format: "%.0f %%", $0) } ?? "–"
        }
        let mean = outcome.meanGlucose.map { String(format: "%.0f mg/dL", $0) } ?? "–"
        let need = outcome.insulinNeedRatio.map { String(format: "Insulinbedarf %+.0f %%", ($0 - 1) * 100) } ?? "Insulinbedarf –"
        return "\(outcome.name): \(outcome.runs)× · \(String(format: "%.1f", outcome.hours)) h · TIR \(percent(outcome.timeInRange)) · unter 70 \(percent(outcome.lowPercent)) (\(outcome.lows)×) · Ø \(mean) · \(need)"
    }
}

/// Several signals together: the illness early warning (`RheosIllness`, body and night signs), and
/// a sustained resistance over hours, which is glucose above the loop's own forecast together with
/// more automatic insulin than on ordinary days. Each is measured against the person's own data.
/// It never doses and never starts a preset; while an illness is likely the base model holds still.
enum RheosResistanceCheck {
    /// Forecast horizon: the loop's eventual glucose against the reading this much later.
    static let horizon: TimeInterval = 3 * 3600

    static func assess(
        dataset: RheosDataset,
        scheduledBasal: [Double],
        illness: RheosIllness.Warning?,
        now: Date,
        calendar: Calendar
    ) -> RheosResistance {
        let excluded = RheosOverrideLearning.windows(dataset.adjustments, now: now)
        let glucose = dataset.glucose.filter { $0.mgdl > 0 }.sorted { $0.date < $1.date }
        let dates = glucose.map(\.date)
        func reading(at date: Date) -> Double? {
            guard let index = RheosStats.nearestIndex(sortedDates: dates, to: date),
                  abs(dates[index].timeIntervalSince(date)) <= 10 * 60 else { return nil }
            return glucose[index].mgdl
        }
        func misses(from: Date, to: Date, skipExcluded: Bool) -> [Double] {
            dataset.states.compactMap { state -> Double? in
                guard state.date >= from, state.date < to, let eventual = state.eventualBG, eventual > 0,
                      !(skipExcluded && RheosOverrideLearning.isExcluded(state.date, excluded)),
                      let later = reading(at: state.date.addingTimeInterval(horizon)) else { return nil }
                return later - eventual
            }
        }
        let recentMisses = misses(from: now.addingTimeInterval(-6 * 3600 - horizon), to: now.addingTimeInterval(-horizon), skipExcluded: false)
        let usualMisses = misses(from: now.addingTimeInterval(-15 * 86400), to: now.addingTimeInterval(-86400), skipExcluded: true)
        var aboveForecast: Double?
        if recentMisses.count >= 24, usualMisses.count >= 200,
           let recent = RheosStats.median(recentMisses), let usual = RheosStats.median(usualMisses) {
            aboveForecast = recent - usual
        }

        let spans = RheosInsulinWindow.tempSpans(dataset.insulin)
        let usual = RheosInsulinWindow.usualByHour(
            dataset: dataset,
            spans: spans,
            scheduledBasal: scheduledBasal,
            excluded: excluded,
            from: now.addingTimeInterval(-15 * 86400),
            to: now.addingTimeInterval(-86400),
            calendar: calendar
        )
        let need = RheosInsulinWindow.needRatio(
            dataset: dataset,
            spans: spans,
            usual: usual,
            scheduledBasal: scheduledBasal,
            start: now.addingTimeInterval(-6 * 3600),
            end: now,
            calendar: calendar
        )
        let insulinRatio = need.map { $0.actual / $0.expected }

        let sustained = (aboveForecast ?? 0) >= 25 && (insulinRatio ?? 0) >= 1.2
        let some = (aboveForecast ?? 0) >= 15 || (insulinRatio ?? 0) >= 1.15
        let signals = illness?.signals.count ?? 0
        let flagged = illness?.flagged == true
        let likely = (flagged && some) || (sustained && signals >= 1)

        var parts: [String] = []
        if let aboveForecast { parts.append(String(format: "Glukose %+.0f mg/dL gegen die Loop-Prognose", aboveForecast)) }
        if let insulinRatio { parts.append(String(format: "Loop-Insulin %+.0f %% der letzten 6 h", (insulinRatio - 1) * 100)) }
        if signals > 0 { parts.append("\(signals) Körper- oder Nachtzeichen") }
        let detail = parts.isEmpty ? "zu wenig Daten" : parts.joined(separator: ", ")
        let line: String
        if likely {
            line = "Mögliche Krankheit: \(detail). Das Basismodell lernt solange nicht. Preset „Krank“ nur, wenn du es bestätigst."
        } else if sustained {
            line = "Anhaltende Resistenz ohne Krankheitszeichen: \(detail)."
        } else {
            line = ""
        }
        return RheosResistance(
            date: now,
            aboveForecast: aboveForecast,
            insulinRatio: insulinRatio,
            sustained: sustained,
            illnessSignals: signals,
            illnessFlagged: flagged,
            likely: likely,
            line: line
        )
    }
}
