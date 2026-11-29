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

// MARK: - Chat intents

/// Local intent detection for chat cards: the preset meaning (`RheosPresetMeaning`), a duration
/// and an optional percent. It only proposes. Nothing runs before „Bestätigen“, and a language
/// model's text never runs anything.
enum RheosChatIntent {
    static let percentRange: ClosedRange<Double> = 50 ... 130
    static let defaultMinutes: Double = 24 * 60
    static let maximumMinutes: Double = 72 * 60
    static let minimumMinutes: Double = 30
    static let eveningHour = 20

    struct OverrideRequest: Equatable {
        var concept: RheosPresetMeaning.Concept
        var percent: Double?
        var minutes: Double
        var ends: Date
        /// The wish was longer than 72 h and was cut to 72 h.
        var clipped: Bool
    }

    /// A negation or a look back: no card.
    static let blockers: Set<String> = [
        "nicht", "kein", "keine", "keinen", "nie", "war", "warst", "waren", "gestern", "vorgestern",
        "letzte", "letzten", "letztes", "letzter", "not", "yesterday"
    ]

    /// A question about the data is not a wish to start something.
    static let questionStarts: Set<String> = [
        "wie", "was", "warum", "wann", "wieso", "weshalb", "welche", "welcher", "welches", "wo", "woran", "wieviel",
        "how", "what", "why", "when", "which"
    ]

    static let numberWords: [String: Double] = [
        "ein": 1, "eine": 1, "einen": 1, "einem": 1, "zwei": 2, "drei": 3, "vier": 4, "funf": 5, "sechs": 6,
        "acht": 8, "zwolf": 12, "one": 1, "two": 2, "three": 3
    ]

    static let weekdays: [String: Int] = [
        "sonntag": 1, "montag": 2, "dienstag": 3, "mittwoch": 4, "donnerstag": 5, "freitag": 6, "samstag": 7,
        "sonnabend": 7, "sunday": 1, "monday": 2, "tuesday": 3, "wednesday": 4, "thursday": 5, "friday": 6,
        "saturday": 7
    ]

    static let switchWords: Set<String> = [
        "umstellen", "umschalten", "wechseln", "wechsle", "wechsel", "schalte", "schalten", "stell", "stelle",
        "nimm", "nutze", "nutzen", "verwende", "verwenden", "aktiviere", "switch", "use"
    ]

    static func isBlocked(_ text: String) -> Bool {
        let words = RheosPresetMeaning.tokens(text)
        guard let first = words.first else { return true }
        return questionStarts.contains(first) || words.contains(where: { blockers.contains($0) })
    }

    /// Used when there is no saved preset of that meaning and the text names no percent.
    static func defaultPercent(_ concept: RheosPresetMeaning.Concept) -> Double {
        switch concept {
        case .krank: return 120
        case .sport: return 70
        case .auftritte: return 100
        }
    }

    static func clampPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 100 }
        return min(max(value.rounded(), percentRange.lowerBound), percentRange.upperBound)
    }

    /// „Ich bin heute krank“ → Krank for 24 h; „Wochenende Wanderschaft“ → Sport until Sunday 20:00.
    static func overrideRequest(in text: String, now: Date, calendar: Calendar) -> OverrideRequest? {
        guard !isBlocked(text) else { return nil }
        let words = RheosPresetMeaning.tokens(text)
        guard let concept = words.lazy.compactMap({ RheosPresetMeaning.concept(of: $0) }).first else { return nil }
        return request(concept: concept, text: text, now: now, calendar: calendar)
    }

    /// Duration and percent from the text. Default 24 h, never longer than 72 h.
    static func request(
        concept: RheosPresetMeaning.Concept,
        text: String,
        now: Date,
        calendar: Calendar
    ) -> OverrideRequest {
        let words = RheosPresetMeaning.tokens(text)
        let numberPattern = #"\b(\d+(?:[.,]\d+)?|ein|eine|einen|einem|zwei|drei|vier|funf|sechs|acht|zwolf|one|two|three)\s*-?\s*"#
        var minutes = defaultMinutes
        if let hours = firstNumber(numberPattern + #"(?:h|std|stunde|stunden|hour|hours)\b"#, in: text), hours > 0 {
            minutes = hours * 60
        } else if let days = firstNumber(numberPattern + #"(?:tag|tage|tagen|day|days)\b"#, in: text), days > 0 {
            minutes = days * 24 * 60
        } else if let weekday = weekday(in: words), let end = evening(weekday: weekday, after: now, calendar: calendar) {
            minutes = end.timeIntervalSince(now) / 60
        }
        let clipped = minutes > maximumMinutes
        let bounded = min(max(minutes, minimumMinutes), maximumMinutes).rounded()
        return OverrideRequest(
            concept: concept,
            percent: percent(in: text),
            minutes: bounded,
            ends: now.addingTimeInterval(bounded * 60),
            clipped: clipped
        )
    }

    static func percent(in text: String) -> Double? {
        firstNumber(#"\b(\d{2,3})\s*(?:%|prozent|percent)"#, in: text).map(clampPercent)
    }

    /// The first capture group of `pattern` in the folded text, as a number.
    static func firstNumber(_ pattern: String, in text: String) -> Double? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let folded = RheosPresetMeaning.fold(text)
        let range = NSRange(folded.startIndex..., in: folded)
        guard let match = regex.firstMatch(in: folded, range: range),
              let captured = Range(match.range(at: 1), in: folded) else { return nil }
        let raw = String(folded[captured]).replacingOccurrences(of: ",", with: ".")
        return Double(raw) ?? numberWords[raw]
    }

    /// „Wochenende“ means until Sunday; „bis Freitag“ until Friday.
    static func weekday(in words: [String]) -> Int? {
        if words.contains(where: { $0.hasPrefix("wochenende") || $0 == "weekend" }) { return 1 }
        for (index, word) in words.enumerated() where (word == "bis" || word == "until") && index + 1 < words.count {
            let next = words[index + 1]
            if let day = weekdays.first(where: { next.hasPrefix($0.key) })?.value { return day }
        }
        return nil
    }

    /// The next `weekday` at 20:00 after `now` (today when it is that day and still before 20:00).
    static func evening(weekday: Int, after now: Date, calendar: Calendar) -> Date? {
        var components = DateComponents()
        components.weekday = weekday
        components.hour = eveningHour
        components.minute = 0
        components.second = 0
        return calendar.nextDate(after: now, matching: components, matchingPolicy: .nextTime)
    }

    /// true = sigmoid, false = logarithmic, nil = no switch asked for.
    static func formulaRequest(in text: String) -> Bool? {
        let words = RheosPresetMeaning.tokens(text)
        guard words.contains(where: { switchWords.contains($0) }) else { return nil }
        let sigmoid = words.firstIndex { $0.hasPrefix("sigmoid") }
        let logarithmic = words.firstIndex { $0.hasPrefix("logarithm") }
        switch (sigmoid, logarithmic) {
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        case let (.some(sigmoidIndex), .some(logIndex)):
            // „von logarithmisch auf sigmoid“: the word after „auf“ wins.
            guard let target = words.firstIndex(where: { $0 == "auf" || $0 == "to" || $0 == "zu" }) else { return nil }
            if sigmoidIndex == target + 1 { return true }
            if logIndex == target + 1 { return false }
            return nil
        case (.none, .none):
            return nil
        }
    }

    static func percentText(_ value: Double) -> String {
        String(format: "%.0f %%", value)
    }

    static func durationText(_ minutes: Double) -> String {
        let rounded = Int(minutes.rounded())
        if rounded >= 60, rounded % 60 == 0 { return "\(rounded / 60) h" }
        if rounded >= 60 { return String(format: "%.1f h", minutes / 60).replacingOccurrences(of: ".", with: ",") }
        return "\(rounded) min"
    }

    static func endText(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "de_DE")
        formatter.dateFormat = "EE dd.MM. HH:mm"
        return formatter.string(from: date)
    }
}

/// Cards for the chat. Each one only describes; the app executes it after „Bestätigen“.
enum RheosChatCards {
    static func startOverride(
        _ request: RheosChatIntent.OverrideRequest,
        presetName: String,
        presetPercent: Double?,
        now: Date,
        calendar: Calendar
    ) -> RheosChatAction {
        let wanted = request.percent ?? presetPercent ?? RheosChatIntent.defaultPercent(request.concept)
        let percent = RheosChatIntent.clampPercent(wanted)
        let percentText = RheosChatIntent.percentText(percent)
        let presetNote = presetPercent == nil
            ? "Es gibt kein Preset „\(presetName)“; Rheos legt ein eigenes befristetes Override an."
            : "Mit den Einstellungen deines Presets „\(presetName)“, aber \(percentText) und befristet. Das Preset selbst bleibt."
        let capNote = abs(wanted - percent) >= 0.5 ? " Erlaubt sind 50–130 %, deshalb \(percentText)." : ""
        let clipNote = request.clipped ? " Länger als 72 h geht nicht; Rheos schlägt 72 h vor." : ""
        return RheosChatAction(
            id: "override-\(UUID().uuidString)",
            createdAt: now,
            kind: RheosChatActionKind.startOverride.rawValue,
            title: "Override „\(presetName)“ \(percentText) für \(RheosChatIntent.durationText(request.minutes)) starten?",
            detail: "Bis \(RheosChatIntent.endText(request.ends, calendar: calendar)), endet von selbst. \(presetNote)\(capNote)\(clipNote) Ein laufendes Override endet dabei. Startet erst mit „Bestätigen“. Kein Bolus.",
            presetName: presetName,
            presetKey: RheosPresetLearning.key(for: presetName),
            percent: percent,
            minutes: request.minutes,
            ends: request.ends
        )
    }

    static func formula(sigmoid: Bool, currentSigmoid: Bool, dynamicISFOn: Bool, now: Date) -> RheosChatAction {
        let target = RheosTunerParameter.sigmoid.format(sigmoid ? 1 : 0)
        let current = RheosTunerParameter.sigmoid.format(currentSigmoid ? 1 : 0)
        let offNote = dynamicISFOn ? "" : " Dynamic ISF ist gerade aus; ohne Dynamic ISF lässt Rheos die Formel stehen."
        return RheosChatAction(
            id: "formula-\(UUID().uuidString)",
            createdAt: now,
            kind: RheosChatActionKind.formula.rawValue,
            title: "Dynamic ISF auf \(target) umstellen?",
            detail: "Jetzt: \(current). Gilt ab dem nächsten Loop, zählt als die eine Einstellungsänderung des Tages, steht im Protokoll und lässt sich rückgängig machen. Nicht während Handy-frei oder einem Override.\(offNote) Kein Bolus.",
            parameter: RheosTunerParameter.sigmoid.rawValue,
            oldValue: currentSigmoid ? 1 : 0,
            newValue: sigmoid ? 1 : 0
        )
    }

    static func tunerLimit(
        _ parameter: RheosTunerParameter,
        old: Double,
        new: Double,
        baseline: Double,
        reason: String,
        now: Date
    ) -> RheosChatAction {
        RheosChatAction(
            id: "tuner-\(UUID().uuidString)",
            createdAt: now,
            kind: RheosChatActionKind.tunerLimit.rawValue,
            title: "\(parameter.title): \(parameter.format(old)) → \(parameter.format(new))?",
            detail: "Das ist mehr als ±30 % vom Startwert \(parameter.format(baseline)). \(reason) Gilt erst mit „Bestätigen“, steht im Protokoll und lässt sich rückgängig machen. Kein Bolus.",
            parameter: parameter.rawValue,
            oldValue: old,
            newValue: new,
            reason: String(reason.prefix(300))
        )
    }

    static func preset(_ proposal: RheosPresetSuggestions.Proposal, now: Date) -> RheosChatAction {
        RheosChatAction(
            id: "\(proposal.kind.rawValue)-\(UUID().uuidString)",
            createdAt: now,
            kind: proposal.kind.rawValue,
            title: proposal.title,
            detail: proposal.detail,
            presetName: proposal.name,
            presetKey: proposal.key,
            percent: proposal.percent,
            oldPercent: proposal.oldPercent,
            minutes: proposal.minutes
        )
    }
}

// MARK: - Preset suggestions

/// From the per-preset outcomes (`RheosPresetLearning`): a preset that often ends low gets a
/// proposal for 10 % less, one that stays high without lows 10 % more; an override started by
/// hand three times in 30 days without a preset gets a proposal to save it. Each is a chat card
/// and changes nothing before „Bestätigen“. A declined one is not proposed again for a week.
enum RheosPresetSuggestions {
    static let minimumRuns = 3
    static let minimumHours = 3.0
    static let step = 10.0
    static let quietDays = 7.0

    struct Proposal: Equatable {
        var kind: RheosChatActionKind
        var key: String
        var name: String
        var oldPercent: Double?
        var percent: Double
        var minutes: Double?
        var title: String
        var detail: String
    }

    static func proposals(
        outcomes: [RheosPresetOutcome],
        presets: [RheosPresetInfo],
        adjustments: [RheosAdjustmentInterval],
        recent: [RheosChatAction],
        now: Date
    ) -> [Proposal] {
        func blocked(_ key: String) -> Bool {
            recent.contains { action in
                guard action.presetKey == key,
                      action.kind == RheosChatActionKind.presetAdjust.rawValue
                      || action.kind == RheosChatActionKind.presetNew.rawValue
                else { return false }
                if action.isOpen { return action.isCurrent(now: now) }
                return now.timeIntervalSince(action.decidedAt ?? action.createdAt) < quietDays * 86400
            }
        }
        var result: [Proposal] = []
        for outcome in outcomes where outcome.runs >= minimumRuns && outcome.hours >= minimumHours && !blocked(outcome.key) {
            guard let preset = presets.first(where: { RheosPresetLearning.key(for: $0.name) == outcome.key }) else { continue }
            let old = preset.percent
            let lowShare = outcome.lowPercent ?? 0
            let lowsPerRun = Double(outcome.lows) / Double(max(outcome.runs, 1))
            let stats = RheosPresetLearning.line(outcome)
            if lowShare >= 4 || lowsPerRun >= 0.5 {
                let target = RheosChatIntent.clampPercent(old - step)
                guard target < old else { continue }
                result.append(Proposal(
                    kind: .presetAdjust,
                    key: outcome.key,
                    name: preset.name,
                    oldPercent: old,
                    percent: target,
                    minutes: nil,
                    title: "\(preset.name): oft tief → \(RheosChatIntent.percentText(target)) statt \(RheosChatIntent.percentText(old))?",
                    detail: "\(stats). Weniger Insulin, solange „\(preset.name)“ läuft. Das gespeicherte Preset ändert sich erst mit „Bestätigen“ und steht dann im Protokoll. Kein Bolus."
                ))
            } else if lowShare < 1, outcome.lows == 0, (outcome.timeInRange ?? 100) < 70, (outcome.meanGlucose ?? 0) >= 160 {
                let target = RheosChatIntent.clampPercent(old + step)
                guard target > old else { continue }
                result.append(Proposal(
                    kind: .presetAdjust,
                    key: outcome.key,
                    name: preset.name,
                    oldPercent: old,
                    percent: target,
                    minutes: nil,
                    title: "\(preset.name): oft hoch → \(RheosChatIntent.percentText(target)) statt \(RheosChatIntent.percentText(old))?",
                    detail: "\(stats). Etwas mehr Insulin, solange „\(preset.name)“ läuft. Das gespeicherte Preset ändert sich erst mit „Bestätigen“ und steht dann im Protokoll. Kein Bolus."
                ))
            }
        }

        // Overrides started by hand, one run per start, the last 30 days.
        let since = now.addingTimeInterval(-30 * 86400)
        var runs: [RheosAdjustmentInterval] = []
        for interval in adjustments.filter({ $0.isOverride && $0.start >= since }).sorted(by: { $0.start < $1.start }) {
            if let last = runs.last,
               abs(last.start.timeIntervalSince(interval.start)) <= 120,
               RheosPresetLearning.key(for: last.name) == RheosPresetLearning.key(for: interval.name) { continue }
            runs.append(interval)
        }
        let presetKeys = Set(presets.map { RheosPresetLearning.key(for: $0.name) })
        let grouped = Dictionary(grouping: runs, by: { RheosPresetLearning.key(for: $0.name) })
        for key in grouped.keys.sorted() {
            guard let group = grouped[key], group.count >= minimumRuns, !key.isEmpty,
                  !presetKeys.contains(key), !blocked(key) else { continue }
            let name = group.max(by: { $0.start < $1.start })?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? key
            // Trio names an unnamed override „Override <date>“; that is no pattern.
            guard !name.isEmpty, !RheosPresetMeaning.fold(name).hasPrefix("override") else { continue }
            let percents = group.compactMap(\.percent).filter { $0 > 0 }
            let percent = RheosChatIntent.clampPercent(RheosStats.median(percents) ?? 100)
            let durations = group.map { $0.effectiveEnd(now: now).timeIntervalSince($0.start) / 60 }.filter { $0 >= 15 }
            let minutes = min(max(((RheosStats.median(durations) ?? 60) / 15).rounded() * 15, 30), RheosChatIntent.maximumMinutes)
            result.append(Proposal(
                kind: .presetNew,
                key: key,
                name: name,
                oldPercent: nil,
                percent: percent,
                minutes: minutes,
                title: "Neues Preset „\(name)“ mit \(RheosChatIntent.percentText(percent)), \(RheosChatIntent.durationText(minutes))?",
                detail: "Du hast „\(name)“ \(group.count)× in 30 Tagen ohne Preset gestartet. Rheos legt es als Preset an, erst mit „Bestätigen“; es startet dabei nicht. Kein Bolus."
            ))
        }
        return result
    }
}

// MARK: - Settings tuner

/// Moves one Trio setting a small step at a time: Max SMB / UAM minutes (±5), the SMB delivery
/// ratio (±0.05), the threshold (±2 mg/dL) and the Dynamic ISF factor (±0.05). At most one change
/// a day across everything. A change is judged after at least a day against the three days before
/// it (time in range, lows, lows after SMB) and kept or reverted; a change toward more insulin is
/// reverted at once after a low under 70 mg/dL within 3 h after an SMB. More than ±30 % from the
/// value the tuner started from needs a chat card. The formula (sigmoid / logarithmic) is never
/// moved here. Override periods and four hours after are left out of every judgement.
enum RheosTuner {
    static let capShare = 0.30
    static let evaluationDelay: TimeInterval = 24 * 3600
    static let stuckLimit: TimeInterval = 7 * 86400
    static let postSMBWindow: TimeInterval = 3 * 3600
    static let lookback: TimeInterval = 3 * 86400

    enum Decision: Equatable {
        case idle(String)
        case keep(RheosTunerChange, String)
        case revert(RheosTunerChange, String, automatic: Bool)
        case change(RheosTunerParameter, old: Double, new: Double, reason: String)
        case beyondCap(RheosTunerParameter, old: Double, new: Double, reason: String)
    }

    static func dayKey(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    static func clock(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func moreInsulin(_ parameter: RheosTunerParameter, old: Double, new: Double) -> Bool {
        parameter.higherGivesMoreInsulin ? new > old : new < old
    }

    static func beyondCap(_ value: Double, baseline: Double) -> Bool {
        guard baseline.isFinite, baseline > 0 else { return false }
        return abs(value - baseline) / baseline > capShare + 1e-9
    }

    /// The data the tuner judges: override periods plus four hours after are left out.
    static func judged(_ dataset: RheosDataset, now: Date) -> RheosDataset {
        RheosOverrideLearning.baseLearningSet(dataset, now: now)
    }

    /// Start of each separate low under 70 mg/dL in `from ..< to` with an SMB (given at or after
    /// `from`) in the three hours before it.
    static func postSMBLows(_ dataset: RheosDataset, from: Date, to: Date) -> [Date] {
        let smbs = dataset.insulin.filter { $0.kind == "smb" && $0.units > 0 && $0.date >= from }.map(\.date)
        guard !smbs.isEmpty else { return [] }
        let glucose = dataset.glucose.filter { $0.mgdl > 0 }.sorted { $0.date < $1.date }
        var result: [Date] = []
        var previous: RheosGlucosePoint?
        for point in glucose {
            let before = previous
            previous = point
            guard point.date >= from, point.date < to, point.mgdl < 70 else { continue }
            let fresh = before.map { $0.mgdl >= 70 || point.date.timeIntervalSince($0.date) > 30 * 60 } ?? true
            guard fresh else { continue }
            if smbs.contains(where: { $0 <= point.date && point.date.timeIntervalSince($0) <= postSMBWindow }) {
                result.append(point.date)
            }
        }
        return result
    }

    static func metrics(_ dataset: RheosDataset, from: Date, to: Date) -> RheosTunerMetrics {
        let values = dataset.glucose.filter { $0.mgdl > 0 && $0.date >= from && $0.date < to }.map(\.mgdl)
        let count = Double(values.count)
        func share(_ test: (Double) -> Bool) -> Double {
            count > 0 ? Double(values.filter(test).count) / count * 100 : 0
        }
        return RheosTunerMetrics(
            readings: values.count,
            days: max(0, to.timeIntervalSince(from)) / 86400,
            timeInRange: share { $0 >= 70 && $0 <= 180 },
            lowPercent: share { $0 < 70 },
            highPercent: share { $0 > 180 },
            postSMBLows: postSMBLows(dataset, from: from, to: to).count
        )
    }

    /// A change with the three days before it as the comparison.
    static func change(
        _ parameter: RheosTunerParameter,
        old: Double,
        new: Double,
        reason: String,
        dataset: RheosDataset,
        now: Date
    ) -> RheosTunerChange {
        let before = metrics(judged(dataset, now: now), from: now.addingTimeInterval(-lookback), to: now)
        let measured = before.readings > 0
        return RheosTunerChange(
            id: UUID().uuidString,
            parameter: parameter.rawValue,
            old: old,
            new: new,
            date: now,
            reason: String(reason.prefix(400)),
            moreInsulin: moreInsulin(parameter, old: old, new: new),
            beforeTIR: measured ? before.timeInRange : nil,
            beforeLowPercent: measured ? before.lowPercent : nil,
            beforePostSMBLowsPerDay: measured ? before.postSMBLowsPerDay : nil,
            outcome: "pending"
        )
    }

    /// Records a written change. `evaluate` false leaves it out of the keep/revert check.
    static func applying(_ change: RheosTunerChange, to state: RheosTunerState, evaluate: Bool, calendar: Calendar) -> RheosTunerState {
        var copy = state
        var entry = change
        if !evaluate { entry.outcome = "manual" }
        var baselines = copy.baselines ?? [:]
        if baselines[entry.parameter] == nil { baselines[entry.parameter] = entry.old }
        copy.baselines = baselines
        copy.lastChangeDay = dayKey(entry.date, calendar: calendar)
        if evaluate { copy.pending = entry }
        copy.history = trimmed((copy.history ?? []) + [entry])
        return copy
    }

    /// Closes the change under evaluation. A revert or undo counts as the day's change.
    static func resolving(
        _ state: RheosTunerState,
        outcome: String,
        note: String,
        now: Date,
        countsAsChange: Bool,
        calendar: Calendar
    ) -> RheosTunerState {
        var copy = state
        if countsAsChange { copy.lastChangeDay = dayKey(now, calendar: calendar) }
        guard var pending = copy.pending else { return copy }
        pending.outcome = outcome
        pending.decidedAt = now
        pending.note = String(note.prefix(300))
        copy.pending = nil
        var history = copy.history ?? []
        if let index = history.lastIndex(where: { $0.id == pending.id }) {
            history[index] = pending
        } else {
            history.append(pending)
        }
        copy.history = trimmed(history)
        return copy
    }

    static func trimmed(_ history: [RheosTunerChange]) -> [RheosTunerChange] {
        history.count > 60 ? Array(history.suffix(60)) : history
    }

    static func recentlyReverted(_ parameter: RheosTunerParameter, moreInsulin: Bool, history: [RheosTunerChange], now: Date) -> Bool {
        history.contains { change in
            change.parameter == parameter.rawValue && change.moreInsulin == moreInsulin
                && ["reverted", "autoReverted", "undone"].contains(change.outcome ?? "")
                && now.timeIntervalSince(change.decidedAt ?? change.date) < 7 * 86400
        }
    }

    /// The next step. The caller writes nothing while Handy-frei or an override runs, and only in
    /// Scharf with the tuner switched on.
    static func decide(
        state: RheosTunerState,
        dataset: RheosDataset,
        values: [RheosTunerParameter: Double],
        dynamicISF: Bool,
        sigmoid: Bool,
        now: Date,
        calendar: Calendar
    ) -> Decision {
        let judgedSet = judged(dataset, now: now)
        if let pending = state.pending {
            if pending.moreInsulin, let low = postSMBLows(dataset, from: pending.date, to: now).first {
                return .revert(
                    pending,
                    "Tief unter 70 mg/dL um \(clock(low, calendar: calendar)), innerhalb von 3 h nach einem SMB. Sofort zurück.",
                    automatic: true
                )
            }
            let age = now.timeIntervalSince(pending.date)
            guard age >= evaluationDelay else {
                return .idle("Die letzte Änderung wird frühestens nach einem Tag bewertet.")
            }
            let after = metrics(judgedSet, from: pending.date, to: now)
            guard after.readings >= 144 else {
                if age >= stuckLimit {
                    return .revert(pending, "Eine Woche lang zu wenig Werte außerhalb von Overrides. Zurück zum alten Wert.", automatic: false)
                }
                return .idle("Seit der letzten Änderung zu wenig Werte außerhalb von Overrides. Bewertung später.")
            }
            var worse: [String] = []
            if let before = pending.beforeLowPercent, after.lowPercent > before + 1 {
                worse.append(String(format: "unter 70 %.1f %% statt %.1f %%", after.lowPercent, before))
            }
            if let before = pending.beforeTIR, after.timeInRange < before - 3 {
                worse.append(String(format: "TIR %.0f %% statt %.0f %%", after.timeInRange, before))
            }
            if let before = pending.beforePostSMBLowsPerDay, after.postSMBLowsPerDay > before + 0.25 {
                worse.append(String(format: "Tiefs nach SMB %.1f statt %.1f pro Tag", after.postSMBLowsPerDay, before))
            }
            if !worse.isEmpty {
                return .revert(pending, "Nach der Änderung schlechter: \(worse.joined(separator: ", ")). Zurück.", automatic: false)
            }
            return .keep(pending, String(
                format: "Behalten: TIR %.0f %%, unter 70 %.1f %%, Tiefs nach SMB %d.",
                after.timeInRange, after.lowPercent, after.postSMBLows
            ))
        }
        guard state.lastChangeDay != dayKey(now, calendar: calendar) else {
            return .idle("Heute gab es schon eine Änderung. Höchstens eine pro Tag.")
        }
        let recent = metrics(judgedSet, from: now.addingTimeInterval(-lookback), to: now)
        guard recent.readings >= 400 else {
            return .idle("Zu wenig Werte der letzten 3 Tage außerhalb von Overrides. Keine Änderung.")
        }
        let summary = String(
            format: "TIR %.0f %%, unter 70 %.1f %%, über 180 %.0f %%, Tiefs nach SMB %d in 3 Tagen",
            recent.timeInRange, recent.lowPercent, recent.highPercent, recent.postSMBLows
        )
        let safer = recent.postSMBLows >= 2 || recent.lowPercent >= 4
        let stronger = !safer && recent.postSMBLows == 0 && recent.lowPercent < 2 && recent.highPercent >= 25
        guard safer || stronger else { return .idle("Stabil: \(summary). Keine Änderung.") }
        var order: [RheosTunerParameter] = safer
            ? [.smbDeliveryRatio, .maxSMBMinutes, .maxUAMMinutes, .threshold]
            : [.maxSMBMinutes, .maxUAMMinutes, .smbDeliveryRatio]
        if dynamicISF { order.append(sigmoid ? .adjustmentFactorSigmoid : .adjustmentFactor) }
        if stronger, recent.lowPercent < 1 { order.append(.threshold) }
        let reason = (safer ? "Weniger Insulin: " : "Etwas mehr Insulin: ") + summary + "."
        var capped: (parameter: RheosTunerParameter, old: Double, new: Double)?
        for parameter in order {
            guard let old = values[parameter], old.isFinite else { continue }
            if recentlyReverted(parameter, moreInsulin: stronger, history: state.history ?? [], now: now) { continue }
            let direction: Double = parameter.higherGivesMoreInsulin == stronger ? 1 : -1
            let new = parameter.clamped(old + direction * parameter.step)
            guard (new - old) * direction > 1e-9 else { continue }
            let baseline = state.baselines?[parameter.rawValue] ?? old
            if beyondCap(new, baseline: baseline) {
                if capped == nil { capped = (parameter, old, new) }
                continue
            }
            return .change(parameter, old: old, new: new, reason: reason)
        }
        if let capped {
            return .beyondCap(capped.parameter, old: capped.old, new: capped.new, reason: reason)
        }
        return .idle("\(summary). Jede Stellschraube ist am Rand oder wurde gerade zurückgenommen.")
    }
}
