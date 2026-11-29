import Foundation

struct RheosBasalSlot: Equatable, Identifiable {
    var id: Int { hour }
    var hour: Int
    var current: Double
    var proposed: Double
}

struct RheosBasalProposal: Equatable {
    var slots: [RheosBasalSlot]
    var material: Bool
    var summary: String
}

enum RheosBasalRecommendation {
    /// Proposed hourly rates from the learned basal factors. Nothing here is written.
    static func propose(
        rates: [(minutes: Int, rate: Double)],
        factors: [Double],
        previous: [Double]?,
        dawnNote: String
    ) -> RheosBasalProposal {
        let slots = (0 ..< 24).map { hour -> RheosBasalSlot in
            let current = rate(at: hour, rates: rates)
            let factor = factors.count == 24 ? min(max(factors[hour], 0.7), 1.2) : 1
            let proposed = (current * factor * 1000).rounded() / 1000
            return RheosBasalSlot(hour: hour, current: current, proposed: max(proposed, 0))
        }
        let next = slots.map(\.proposed)
        let material = materiallyDifferent(previous: previous, next: next)
        let summary = "Vorschlag für das Trio-Basalprofil, noch nicht gespeichert und nicht an die Pumpe gesendet. "
            + (material ? "Die Stundenraten haben sich deutlich geändert. " : "Gegen den letzten Vorschlag ist wenig neu. ")
            + dawnNote
            + " Erst ein Tipp übernimmt das Profil. Trio kann es dann als Fallback ohne iPhone an die Pumpe geben."
        return RheosBasalProposal(slots: slots, material: material, summary: summary)
    }

    static func materiallyDifferent(previous: [Double]?, next: [Double], threshold: Double = 0.08) -> Bool {
        guard let previous, previous.count == next.count, !previous.isEmpty else { return true }
        let changes = zip(previous, next).map { old, new -> Double in
            guard old > 0 else { return new == 0 ? 0 : 1 }
            return abs(new - old) / old
        }
        let mean = changes.reduce(0, +) / Double(changes.count)
        return mean >= threshold
    }

    private static func rate(at hour: Int, rates: [(minutes: Int, rate: Double)]) -> Double {
        let minute = hour * 60
        let active = rates.filter { $0.minutes <= minute }.max { $0.minutes < $1.minutes }
            ?? rates.min { $0.minutes < $1.minutes }
        return active?.rate ?? 0
    }
}

struct RheosWakeSample: Equatable {
    var wakeHour: Double
    /// Rise from 05:00 to 08:00, mg/dL. Clock-bound.
    var clockRise: Double
    /// Rise from wake to 90 minutes later, mg/dL.
    var wakeRise: Double
}

enum RheosWakeKind: String, Codable, Equatable {
    case dawn
    case feetOnFloor
    case unclear
}

struct RheosWakeState: Codable, Equatable {
    var enabled: Bool = false
    var confirmed: Bool = false
    var kind: String = RheosWakeKind.unclear.rawValue
    var lastWake: Date? = nil
    var pattern: String = ""
}

enum RheosWake {
    /// Early and late mornings. A clock-bound rise stays in the basal proposal.
    /// A wake-bound rise is a morning window, not a change of the saved basal file.
    static func classify(_ samples: [RheosWakeSample]) -> RheosWakeKind {
        let early = samples.filter { $0.wakeHour < 7 }
        let late = samples.filter { $0.wakeHour >= 8 }
        guard early.count >= 3, late.count >= 3 else { return .unclear }
        let clockGap = abs(median(early.map(\.clockRise)) - median(late.map(\.clockRise)))
        let wakeGap = abs(median(early.map(\.wakeRise)) - median(late.map(\.wakeRise)))
        if clockGap < 15, wakeGap >= 20 { return .dawn }
        if wakeGap < 15, clockGap >= 20 { return .feetOnFloor }
        return .unclear
    }

    /// Wake-up times from Health's sleep segments. The dataset holds one interval per sleep stage
    /// (core, deep, REM …), so a night has dozens of them; each end is not a wake. Segments closer
    /// than an hour are one night, a night needs at least three hours of sleep (no naps), and the
    /// night's last end is the wake time.
    static func wakeTimes(sleep: [RheosSleepInterval]) -> [Date] {
        let asleep = sleep
            .filter { RheosSleepNights.asleepStages.contains($0.stage) && $0.end > $0.start }
            .sorted { $0.start < $1.start }
        var nights: [(start: Date, end: Date, spans: [(start: Date, end: Date)])] = []
        for segment in asleep {
            if let last = nights.last, segment.start.timeIntervalSince(last.end) <= RheosSleepNights.maximumGap {
                nights[nights.count - 1].end = max(last.end, segment.end)
                nights[nights.count - 1].spans.append((start: segment.start, end: segment.end))
            } else {
                nights.append((start: segment.start, end: segment.end, spans: [(start: segment.start, end: segment.end)]))
            }
        }
        return nights
            .filter { RheosSleepNights.unionHours($0.spans) >= RheosSleepNights.minimumNightHours }
            .map { $0.end }
    }

    static func samples(glucose: [RheosGlucosePoint], sleepEnds: [Date], calendar: Calendar) -> [RheosWakeSample] {
        sleepEnds.compactMap { wake in
            let hour = calendar.component(.hour, from: wake)
            let minute = calendar.component(.minute, from: wake)
            let day = calendar.startOfDay(for: wake)
            guard let at5 = nearest(glucose, day.addingTimeInterval(5 * 3600)),
                  let at8 = nearest(glucose, day.addingTimeInterval(8 * 3600)),
                  let atWake = nearest(glucose, wake),
                  let later = nearest(glucose, wake.addingTimeInterval(90 * 60)) else { return nil }
            return RheosWakeSample(
                wakeHour: Double(hour) + Double(minute) / 60,
                clockRise: at8 - at5,
                wakeRise: later - atWake
            )
        }
    }

    private static func nearest(_ glucose: [RheosGlucosePoint], _ date: Date) -> Double? {
        glucose.filter { abs($0.date.timeIntervalSince(date)) <= 45 * 60 }.min {
            abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date))
        }?.mgdl
    }

    static func minutesSinceWake(now: Date, wake: Date?) -> Double? {
        guard let wake, now >= wake else { return nil }
        return now.timeIntervalSince(wake) / 60
    }

    /// Feet-on-the-floor window: 15 to 120 minutes after waking, basal up and ISF down, inside the band.
    /// Schatten returns the same numbers with `apply` false so they are only logged.
    ///
    /// The factor vectors are indexed by clock hour. `currentHour` is the clock hour of `now`; the
    /// hours raised are the clock hours from now to the end of the window (at most two). Older code
    /// used the hours since waking (0 or 1) as the index, which raised midnight and 1 am instead.
    static func window(
        factors: RheosHourlyFactors,
        minutesSinceWake: Double?,
        currentHour: Int,
        kind: RheosWakeKind,
        enabled: Bool,
        confirmed: Bool,
        modeIsScharf: Bool,
        band: ClosedRange<Double>
    ) -> (factors: RheosHourlyFactors, apply: Bool, line: String) {
        guard kind == .feetOnFloor, let minutes = minutesSinceWake, minutes >= 15, minutes <= 120,
              currentHour >= 0, currentHour < 24 else {
            return (factors, false, "")
        }
        var copy = factors
        // Minutes left in the window decide whether it reaches into the next clock hour too.
        let remaining = 120 - minutes
        let hours = remaining >= 60 ? [currentHour, (currentHour + 1) % 24] : [currentHour]
        for hour in hours {
            if copy.basal.count == 24 {
                copy.basal[hour] = min(max(copy.basal[hour] * 1.1, band.lowerBound), band.upperBound)
            }
            if copy.isf.count == 24 {
                copy.isf[hour] = min(max(copy.isf[hour] / 1.1, band.lowerBound), band.upperBound)
            }
        }
        let apply = enabled && confirmed && modeIsScharf
        let line = apply
            ? " Aufwachfenster aktiv, Basal und ISF nur im Band. Trio-SMB gibt ab, Rheos gibt keinen Bolus."
            : " Nach dem Aufwachen würde Rheos Basal und ISF im Band anheben. Noch keine Wirkung."
        return (copy, apply, line)
    }

    static func shouldAskAgain(previous: String, current: RheosWakeKind) -> Bool {
        guard !previous.isEmpty, current != .unclear else { return false }
        return previous != current.rawValue
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[sorted.count / 2]
    }
}

/// Autosens works on the profile Rheos already scaled, so the two multiply, and both react to the
/// same change in sensitivity. Here the product stays inside Trio's autosens min/max: basal × ratio
/// and ratio ÷ ISF factor. 1 is always allowed, so the cap never pushes a factor past neutral.
/// The carb ratio is not touched by autosens and is not capped.
enum RheosAutosensCap {
    static func cap(_ factors: RheosHourlyFactors, autosensRatio: Double, band: ClosedRange<Double>) -> RheosHourlyFactors {
        guard autosensRatio.isFinite, autosensRatio > 0,
              factors.basal.count == 24, factors.isf.count == 24 else { return factors }
        let basalLow = min(1, band.lowerBound / autosensRatio)
        let basalHigh = max(1, band.upperBound / autosensRatio)
        let isfLow = min(1, autosensRatio / band.upperBound)
        let isfHigh = max(1, autosensRatio / band.lowerBound)
        var capped = factors
        capped.basal = factors.basal.map { min(max($0, basalLow), basalHigh) }
        capped.isf = factors.isf.map { min(max($0, isfLow), isfHigh) }
        return capped
    }
}

/// Autosens (and Dynamic ISF, whose ratio Trio reports the same way) already react to a change in
/// sensitivity. When Rheos points the same way, the part autosens covers is taken out of the Rheos
/// factor, so one resistance is not applied twice: basal 1.2 with autosens 1.1 becomes 1.2 / 1.1.
/// A factor never crosses 1 by this, and factors pointing the other way stay as they are.
/// The carb ratio is not touched by autosens and stays.
enum RheosDoubleCount {
    static func discount(_ factors: RheosHourlyFactors, autosensRatio: Double?, band: ClosedRange<Double>) -> RheosHourlyFactors {
        guard let ratio = autosensRatio, ratio.isFinite, ratio > 0, abs(ratio - 1) > 0.000_1,
              factors.basal.count == 24, factors.isf.count == 24 else { return factors }
        var copy = factors
        copy.basal = factors.basal.map { basal -> Double in
            let value: Double
            if basal > 1, ratio > 1 {
                value = max(1, basal / ratio)
            } else if basal < 1, ratio < 1 {
                value = min(1, basal / ratio)
            } else {
                value = basal
            }
            return min(max(value, band.lowerBound), band.upperBound)
        }
        // ISF below 1 means more insulin, as autosens above 1 does (it divides ISF by the ratio).
        copy.isf = factors.isf.map { isf -> Double in
            let value: Double
            if isf < 1, ratio > 1 {
                value = min(1, isf * ratio)
            } else if isf > 1, ratio < 1 {
                value = max(1, isf * ratio)
            } else {
                value = isf
            }
            return min(max(value, band.lowerBound), band.upperBound)
        }
        return copy
    }

    /// Mean share of the Rheos basal and ISF movement that autosens already covers, 0…1. For the text.
    static func coveredShare(_ factors: RheosHourlyFactors, autosensRatio: Double?, band: ClosedRange<Double>) -> Double {
        let discounted = discount(factors, autosensRatio: autosensRatio, band: band)
        let before = (factors.basal + factors.isf).map { abs($0 - 1) }.reduce(0, +)
        guard before > 0.000_1 else { return 0 }
        let after = (discounted.basal + discounted.isf).map { abs($0 - 1) }.reduce(0, +)
        return min(1, max(0, 1 - after / before))
    }
}

enum RheosDynamicISF {
    static func neutralize(_ factors: RheosHourlyFactors, dynamicISFOn: Bool) -> RheosHourlyFactors {
        guard dynamicISFOn else { return factors }
        var copy = factors
        if !copy.isf.isEmpty { copy.isf = Array(repeating: 1, count: copy.isf.count) }
        return copy
    }

    /// Both pointing the same way for a while means the same need may be counted twice.
    static func doubleCountWarning(meanBasalFactor: Double, autosensRatio: Double?) -> String? {
        guard let autosensRatio else { return nil }
        if meanBasalFactor > 1.05, autosensRatio > 1.05 {
            return "Rheos-Basal und Autosens zeigen beide nach oben. Das kann doppelt zählen. Bitte mit dem Team prüfen. Rheos ändert Autosens nicht."
        }
        if meanBasalFactor < 0.95, autosensRatio < 0.95 {
            return "Rheos-Basal und Autosens zeigen beide nach unten. Das kann doppelt zählen. Bitte mit dem Team prüfen. Rheos ändert Autosens nicht."
        }
        return nil
    }
}

enum RheosDataQuality {
    /// Drops points that should not teach the model. Alarms are untouched.
    static func excludingUnusable(_ dataset: RheosDataset, calendar: Calendar, now: Date = Date()) -> RheosDataset {
        var copy = RheosCare.excludingCompression(dataset, calendar: calendar)
        let warmup = warmupDates(glucose: copy.glucose)
        let sites = siteDates(glucose: copy.glucose, sites: []) // patch sites live outside the dataset
        let occlusion = occlusionDates(glucose: copy.glucose, now: now)
        let blocked = warmup.union(sites).union(occlusion)
        copy.glucose = copy.glucose.filter { !blocked.contains($0.date.timeIntervalSince1970) }
        return copy
    }

    static func excludingUnusable(_ dataset: RheosDataset, sites: [RheosPatchSite], calendar: Calendar, now: Date = Date()) -> RheosDataset {
        var copy = excludingUnusable(dataset, calendar: calendar, now: now)
        let blocked = siteDates(glucose: dataset.glucose, sites: sites)
        copy.glucose = copy.glucose.filter { !blocked.contains($0.date.timeIntervalSince1970) }
        return copy
    }

    static func warmupDates(glucose: [RheosGlucosePoint]) -> Set<TimeInterval> {
        let sorted = glucose.filter { $0.mgdl > 0 }.sorted { $0.date < $1.date }
        guard sorted.count >= 2 else { return [] }
        var blocked = Set<TimeInterval>()
        for index in 1 ..< sorted.count {
            let gap = sorted[index].date.timeIntervalSince(sorted[index - 1].date)
            guard gap >= 45 * 60 else { continue }
            let start = sorted[index].date
            for point in sorted where point.date >= start && point.date <= start.addingTimeInterval(2 * 3600) {
                blocked.insert(point.date.timeIntervalSince1970)
            }
        }
        return blocked
    }

    static func siteDates(glucose: [RheosGlucosePoint], sites: [RheosPatchSite]) -> Set<TimeInterval> {
        var blocked = Set<TimeInterval>()
        for site in sites {
            for point in glucose where point.date >= site.started && point.date <= site.started.addingTimeInterval(6 * 3600) {
                blocked.insert(point.date.timeIntervalSince1970)
            }
        }
        return blocked
    }

    static func occlusionDates(glucose: [RheosGlucosePoint], now: Date) -> Set<TimeInterval> {
        let recent = glucose.filter { $0.date >= now.addingTimeInterval(-2 * 3600) && $0.mgdl >= 250 }
        guard recent.count >= 4,
              let first = recent.min(by: { $0.date < $1.date }),
              let last = recent.max(by: { $0.date < $1.date }),
              last.date.timeIntervalSince(first.date) >= 60 * 60,
              last.mgdl >= first.mgdl - 15
        else { return [] }
        return Set(recent.map { $0.date.timeIntervalSince1970 })
    }
}

struct RheosHourDecision: Codable, Equatable, Identifiable {
    var id: String
    var date: Date
    var hour: Int
    var basal: Double
    var isf: Double
    var carbRatio: Double
    var inputs: String
    var reason: String
    var autosensRatio: Double?
    var applied: Bool
    /// First time this same situation was seen. Missing on older files.
    var since: Date? = nil
    /// How often this row was refreshed without a material change.
    var repeatCount: Int? = nil
}

enum RheosDecisionLog {
    static func entry(
        now: Date,
        factors: RheosHourlyFactors,
        inputs: String,
        reason: String,
        autosensRatio: Double?,
        applied: Bool
    ) -> RheosHourDecision {
        let hour = Calendar.current.component(.hour, from: now)
        return RheosHourDecision(
            id: "\(Int(now.timeIntervalSince1970))-\(hour)",
            date: now,
            hour: hour,
            basal: factors.basal.count == 24 ? factors.basal[hour] : 1,
            isf: factors.isf.count == 24 ? factors.isf[hour] : 1,
            carbRatio: factors.carbRatio.count == 24 ? factors.carbRatio[hour] : 1,
            inputs: inputs,
            reason: reason,
            autosensRatio: autosensRatio,
            applied: applied
        )
    }

    /// A new row only when the hour changes or the situation actually changes.
    /// Otherwise the last row keeps its start time and counts the refresh.
    static func appending(
        _ log: [RheosHourDecision],
        _ entry: RheosHourDecision,
        calendar: Calendar = .current
    ) -> [RheosHourDecision] {
        var copy = log
        if let last = copy.last,
           !materialChange(from: last, to: entry),
           calendar.isDate(last.date, equalTo: entry.date, toGranularity: .hour)
        {
            var updated = entry
            updated.id = last.id
            updated.since = last.since ?? last.date
            updated.repeatCount = (last.repeatCount ?? 1) + 1
            copy[copy.count - 1] = updated
        } else {
            var fresh = entry
            if fresh.since == nil { fresh.since = fresh.date }
            if fresh.repeatCount == nil { fresh.repeatCount = 1 }
            copy.append(fresh)
        }
        if copy.count > 24 * 14 { copy.removeFirst(copy.count - 24 * 14) }
        return copy
    }

    static func materialChange(from last: RheosHourDecision, to entry: RheosHourDecision) -> Bool {
        if last.applied != entry.applied { return true }
        if abs(last.basal - entry.basal) > 0.02 { return true }
        if abs(last.isf - entry.isf) > 0.02 { return true }
        if abs(last.carbRatio - entry.carbRatio) > 0.02 { return true }
        return signature(last.reason) != signature(entry.reason) || signature(last.inputs) != signature(entry.inputs)
    }

    /// Digits drop out, so "60 unter 500" and "61 unter 500" are the same sentence.
    static func signature(_ text: String) -> String {
        String(text.unicodeScalars.filter { !CharacterSet.decimalDigits.contains($0) })
    }
}

enum RheosLearningReport {
    static func local(decisionReason: String, shadow: String, confidence: String) -> String {
        "Lernbericht, lokal formuliert. \(decisionReason) \(shadow) Vertrauen: \(confidence). Das ist keine Therapieanweisung und kein Bolus."
    }

    static func confidence(samples: Int, trained: Bool) -> String {
        if trained, samples >= 500 { return "hoch genug für einen Schattenvergleich" }
        if samples >= 200 { return "noch dünn" }
        return "zu wenig Daten"
    }
}

enum RheosCloudPolicy {
    static let key = "rheos.cloudAnalysis"

    static func allowsCloud(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? false
    }
}

enum RheosUpkeep {
    static let exportKey = "rheos.lastExport"

    static func exportReminder(lastExport: Date?, hasData: Bool, now: Date) -> String? {
        guard hasData else { return nil }
        guard let lastExport else {
            return "Der Lernstand wurde noch nicht exportiert. Ein Export liegt nur bei dir."
        }
        if now.timeIntervalSince(lastExport) >= 14 * 86400 {
            return "Der letzte Export des Lernstands ist über 14 Tage her."
        }
        return nil
    }

    static func loopWarning(lastLoop: Date?, now: Date) -> String? {
        guard let lastLoop else { return "Kein Loop-Zeitpunkt gespeichert. Aktiv ist dann nur das Pumpenbasal." }
        if now.timeIntervalSince(lastLoop) >= 45 * 60 {
            return "Der Loop hat seit mindestens 45 Minuten nicht gerechnet. Aktiv ist das Pumpenbasal, nicht Rheos."
        }
        return nil
    }
}

enum RheosMealText {
    /// No sample numbers. A model copies 0,0,0 when the prompt shows that object.
    static func prompt(for description: String) -> String {
        """
        Schätze Kohlenhydrate, Fett und Protein in Gramm für diese Mahlzeit: \(description).
        Antworte nur mit einem JSON-Objekt. Die Schlüssel heißen carbs, fat, protein und kcal.
        Jeder Wert ist eine realistische Zahl in Gramm, kein Platzhalter. Eine echte Mahlzeit hat nicht bei allen drei Nährwerten 0. Kein Bolus.
        """
    }

    /// System prompt for meal requests to api.x.ai, so the answer stays short and fast.
    static let compactSystem = """
    Du schätzt Nährwerte einer Mahlzeit. Antworte nur mit einem kompakten JSON-Objekt in einer Zeile \
    mit den Zahlen-Schlüsseln carbs, fat, protein (Gramm) und kcal. Kein weiterer Text, kein Markdown, \
    keine Begründung. Kein Bolus.
    """

    static let photoPrompt = """
    Schätze Kohlenhydrate, Fett und Protein in Gramm für das Foto.
    Antworte nur mit einem JSON-Objekt. Die Schlüssel heißen carbs, fat, protein und kcal.
    Jeder Wert ist eine realistische Zahl in Gramm, kein Platzhalter. Nicht alle drei Nährwerte dürfen 0 sein. Kein Bolus.
    """
}
