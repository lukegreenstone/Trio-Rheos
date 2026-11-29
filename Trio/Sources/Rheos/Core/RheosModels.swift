import Foundation

/// User-configurable Rheos band. Defaults match Trio's autosens defaults (0.7–1.2).
///
/// The band that is actually applied is the intersection of this configuration with
/// the autosens min/max Trio is already using. Rheos cannot widen those limits.
struct RheosBounds: Codable, Equatable {
    var minimumMultiplier: Double = RheosReference.defaultMinimumMultiplier
    var maximumMultiplier: Double = RheosReference.defaultMaximumMultiplier
    var maxDailyChange: Double = RheosReference.defaultMaxDailyChange
    /// Same-day context may move a factor by at most this fraction (0.10 = 10%).
    var maxContextNudge: Double = RheosReference.defaultMaxContextNudge
    /// Largest factor step on the first Scharf day. Clamped to 0.10...0.20.
    var firstDayMaxChange: Double = RheosReference.defaultFirstDayChange
    /// Largest factor step after that day. Still inside the band.
    var laterDayMaxChange: Double = RheosReference.defaultLaterDayChange
    var minimumDays: Int = 14
    var minimumGlucoseSamples: Int = 500
    var minimumImprovement: Double = 0.02
    /// Limits beyond Rheos' own ±30 % (`RheosCaps.autonomous`). Set only when the person confirmed a
    /// chat proposal (`RheosCaps.applying`). Nil in older files and by default.
    var confirmedMinimum: Double? = nil
    var confirmedMaximum: Double? = nil

    func sanitized() -> RheosBounds {
        var copy = self
        if !copy.minimumMultiplier.isFinite { copy.minimumMultiplier = RheosReference.defaultMinimumMultiplier }
        if !copy.maximumMultiplier.isFinite { copy.maximumMultiplier = RheosReference.defaultMaximumMultiplier }
        if copy.minimumMultiplier > copy.maximumMultiplier {
            swap(&copy.minimumMultiplier, &copy.maximumMultiplier)
        }
        let daily = copy.maxDailyChange.isFinite ? copy.maxDailyChange : RheosReference.defaultMaxDailyChange
        copy.maxDailyChange = min(max(daily, 0.01), RheosReference.maxDailyChangeCap)
        let nudge = copy.maxContextNudge.isFinite ? copy.maxContextNudge : RheosReference.defaultMaxContextNudge
        copy.maxContextNudge = min(max(nudge, 0.01), RheosReference.maxContextNudgeCap)
        let first = copy.firstDayMaxChange.isFinite ? copy.firstDayMaxChange : RheosReference.defaultFirstDayChange
        copy.firstDayMaxChange = min(
            max(first, RheosReference.minimumFirstDayChange),
            RheosReference.maximumFirstDayChange
        )
        let later = copy.laterDayMaxChange.isFinite ? copy.laterDayMaxChange : RheosReference.defaultLaterDayChange
        copy.laterDayMaxChange = min(max(later, copy.firstDayMaxChange), RheosReference.maximumLaterDayChange)
        copy.minimumDays = max(copy.minimumDays, 7)
        copy.minimumGlucoseSamples = max(copy.minimumGlucoseSamples, 200)
        let improvement = copy.minimumImprovement.isFinite ? copy.minimumImprovement : 0.02
        copy.minimumImprovement = min(max(improvement, 0), 0.5)
        if let confirmed = copy.confirmedMinimum {
            copy.confirmedMinimum = confirmed.isFinite
                ? min(max(confirmed, RheosCaps.absolute.lowerBound), RheosCaps.autonomous.lowerBound)
                : nil
        }
        if let confirmed = copy.confirmedMaximum {
            copy.confirmedMaximum = confirmed.isFinite
                ? max(min(confirmed, RheosCaps.absolute.upperBound), RheosCaps.autonomous.upperBound)
                : nil
        }
        return copy
    }

    /// The widest range Rheos may use: ±30 % on its own, more only where the person confirmed it.
    var capRange: ClosedRange<Double> {
        let low = confirmedMinimum.map { min(max($0, RheosCaps.absolute.lowerBound), RheosCaps.autonomous.lowerBound) }
            ?? RheosCaps.autonomous.lowerBound
        let high = confirmedMaximum.map { max(min($0, RheosCaps.absolute.upperBound), RheosCaps.autonomous.upperBound) }
            ?? RheosCaps.autonomous.upperBound
        return low ... high
    }

    /// Intersection of the configured band with Trio's current autosens window, and never wider
    /// than `capRange` (±30 % unless the person confirmed more).
    func effectiveRange(autosensMin: Double, autosensMax: Double) -> ClosedRange<Double> {
        let range = autosensRange(autosensMin: autosensMin, autosensMax: autosensMax)
        let cap = capRange
        let lower = min(max(range.lowerBound, cap.lowerBound), cap.upperBound)
        let upper = max(min(range.upperBound, cap.upperBound), cap.lowerBound)
        return min(lower, upper) ... max(lower, upper)
    }

    private func autosensRange(autosensMin: Double, autosensMax: Double) -> ClosedRange<Double> {
        var low = autosensMin
        var high = autosensMax
        if !low.isFinite || !high.isFinite || low <= 0 || high <= 0 {
            low = RheosReference.defaultMinimumMultiplier
            high = RheosReference.defaultMaximumMultiplier
        }
        if low > high {
            swap(&low, &high)
        }
        let configuredLow = minimumMultiplier.isFinite ? minimumMultiplier : RheosReference.defaultMinimumMultiplier
        let configuredHigh = maximumMultiplier.isFinite ? maximumMultiplier : RheosReference.defaultMaximumMultiplier
        let lower = min(max(min(configuredLow, configuredHigh), low), high)
        let upper = min(max(max(configuredLow, configuredHigh), low), high)
        return lower ... upper
    }
}

/// Per-hour multipliers. 1.0 leaves the user's profile value unchanged.
/// Basal is multiplied directly. ISF and carb ratio use the same stored multiplier
/// on the profile number (a value below 1 lowers ISF or the carb ratio).
struct RheosHourlyFactors: Codable, Equatable {
    var basal: [Double]
    var isf: [Double]
    var carbRatio: [Double]

    static let identity = RheosHourlyFactors(
        basal: Array(repeating: 1, count: 24),
        isf: Array(repeating: 1, count: 24),
        carbRatio: Array(repeating: 1, count: 24)
    )

    var isIdentity: Bool {
        guard basal.count == 24, isf.count == 24, carbRatio.count == 24 else { return false }
        return (basal + isf + carbRatio).allSatisfy { abs($0 - 1) < 0.000_000_1 }
    }

    func clamped(to band: ClosedRange<Double>) -> RheosHourlyFactors {
        guard basal.count == 24, isf.count == 24, carbRatio.count == 24 else { return .identity }
        func clampList(_ values: [Double]) -> [Double] {
            values.map { min(max($0, band.lowerBound), band.upperBound) }
        }
        return RheosHourlyFactors(
            basal: clampList(basal),
            isf: clampList(isf),
            carbRatio: clampList(carbRatio)
        )
    }

    func stepped(from last: RheosHourlyFactors, maxStep: Double, band: ClosedRange<Double>) -> RheosHourlyFactors {
        let base = last.clamped(to: band)
        let target = clamped(to: band)
        func step(_ from: [Double], _ toward: [Double]) -> [Double] {
            zip(from, toward).map { current, goal in
                let delta = goal - current
                let limited = current + min(max(delta, -maxStep), maxStep)
                return min(max(limited, band.lowerBound), band.upperBound)
            }
        }
        return RheosHourlyFactors(
            basal: step(base.basal, target.basal),
            isf: step(base.isf, target.isf),
            carbRatio: step(base.carbRatio, target.carbRatio)
        )
    }

    func multiplier(at hour: Int, _ values: [Double]) -> Double {
        guard values.count == 24, hour >= 0, hour < 24 else { return 1 }
        return values[hour]
    }
}

struct RheosAppliedState: Codable, Equatable {
    var factors: RheosHourlyFactors
    var appliedAt: Date
}

struct RheosWalkForwardResult: Codable, Equatable {
    var passed: Bool
    var modelMAE: Double?
    var baselineMAE: Double?
    var dayCount: Int
    var sampleCount: Int
    var reason: String
}

struct RheosProfileDecision: Codable, Equatable {
    var mode: RheosMode
    var code: RheosDecisionCode
    var applied: Bool
    var reason: String
    var factors: RheosHourlyFactors
    /// Rate-limited glucose model before today's context nudge. Nil in older files.
    var slowFactors: RheosHourlyFactors?
    var learnedFactors: RheosHourlyFactors
    var walkForward: RheosWalkForwardResult
    var evaluatedAt: Date
    var bandMinimum: Double
    var bandMaximum: Double
    /// Hourly ISF factors Rheos learned before Dynamic ISF set them to 1. Lets the Pilot compare
    /// the Rheos ISF with Trio's ISF while Dynamic ISF stays on. Nil in older files.
    var fittedISF: [Double]? = nil

    static func inactive(mode: RheosMode, reason: String, now: Date) -> RheosProfileDecision {
        let code: RheosDecisionCode = mode == .aus ? .off : .shadow
        return RheosProfileDecision(
            mode: mode,
            code: code,
            applied: false,
            reason: reason,
            factors: .identity,
            slowFactors: .identity,
            learnedFactors: .identity,
            walkForward: RheosWalkForwardResult(
                passed: false,
                modelMAE: nil,
                baselineMAE: nil,
                dayCount: 0,
                sampleCount: 0,
                reason: reason
            ),
            evaluatedAt: now,
            bandMinimum: RheosReference.defaultMinimumMultiplier,
            bandMaximum: RheosReference.defaultMaximumMultiplier
        )
    }
}

struct RheosGlucosePoint: Codable, Equatable {
    var date: Date
    var mgdl: Double
}

struct RheosInsulinEvent: Codable, Equatable {
    var date: Date
    var units: Double
    var kind: String
    /// Temp basals only: programmed rate (U/h) and duration (minutes). Older files have neither.
    var rate: Double? = nil
    var minutes: Double? = nil
}

struct RheosMealEvent: Codable, Equatable, Identifiable {
    var id: String
    var date: Date
    var carbs: Double
    var fat: Double
    var protein: Double
    var note: String
    var acknowledged: Bool
}

struct RheosStatePoint: Codable, Equatable {
    var date: Date
    var iob: Double? = nil
    var cob: Double? = nil
    /// Dynamic ISF from that loop cycle, mg/dL per unit. Reporting only.
    var dynamicISF: Double? = nil
    /// What oref saw and decided in that cycle, for the Rheos Pilot replay. Older files have none.
    var glucose: Double? = nil
    var eventualBG: Double? = nil
    var carbRatio: Double? = nil
    var target: Double? = nil
    var rate: Double? = nil
    var duration: Double? = nil
    var smb: Double? = nil
}

/// Autosens ratio and dynamic ISF read from the current Trio loop. Not a second bound.
struct RheosLoopReading: Codable, Equatable {
    var autosensRatio: Double
    var dynamicISF: Double?
    var recordedAt: Date
}

struct RheosAdjustmentInterval: Codable, Equatable, Identifiable {
    var id: String
    var name: String
    var kind: String
    var start: Date
    var end: Date? = nil
    var percent: Double? = nil
    var targetMgdl: Double? = nil
    /// Planned length of a running override, so an expired row is not taken as still active.
    /// Nil in older files.
    var minutes: Double? = nil
    var indefinite: Bool? = nil

    var isOverride: Bool { kind == "override" || kind == "overrideRun" }

    /// When it ended or will end. A running override without a planned end counts until `now`.
    func effectiveEnd(now: Date) -> Date {
        if let end { return end }
        if indefinite != true, let minutes, minutes > 0 {
            return min(start.addingTimeInterval(minutes * 60), max(now, start))
        }
        return max(now, start)
    }

    func isActive(at now: Date) -> Bool {
        guard start <= now else { return false }
        if let end { return end > now }
        if indefinite != true, let minutes, minutes > 0 {
            return start.addingTimeInterval(minutes * 60) > now
        }
        return true
    }
}

struct RheosNote: Codable, Equatable {
    var date: Date
    var text: String
}

struct RheosWearableDay: Codable, Equatable, Identifiable {
    var id: String { day.timeIntervalSince1970.description }
    var day: Date
    var restingHeartRate: Double? = nil
    var heartRate: Double? = nil
    var hrvSDNN: Double? = nil
    var respiratoryRate: Double? = nil
    var oxygenSaturation: Double? = nil
    var wristTemperature: Double? = nil
    var steps: Double? = nil
    var activeEnergy: Double? = nil
    var workoutMinutes: Double? = nil
    var sleepHours: Double? = nil
    /// 0–100, 50 is this person's usual morning (`RheosRecovery`). From the night before this day.
    var recoveryScore: Double? = nil
    /// 0–100 from duration against the person's own need, efficiency, deep and REM sleep, and timing.
    var sleepScore: Double? = nil
    /// What moved the recovery score, against this person's own nights. For the sheet and the chat.
    var recoveryNote: String? = nil
    /// Night signals that can point to an illness, against the person's own nights (`RheosIllness`).
    var illnessSignals: [RheosIllnessSignal]? = nil
}

/// One sign of a possible illness against the person's own baseline. `kind` is "heart", "hrv",
/// "breathing", "temperature", "sleep", "insulin" or "glucose".
struct RheosIllnessSignal: Codable, Equatable {
    var kind: String
    var text: String
}

/// One night's main sleep, assigned to the day the person woke up, with what Apple Health measured
/// inside that sleep window. Bevel-style: heart rate and HRV only from the sleep window, HRV as
/// RMSSD from the watch's beat-to-beat series where available.
struct RheosNight: Codable, Equatable {
    /// Start of the wake-up day.
    var day: Date
    var start: Date
    var end: Date
    var asleepHours: Double
    var deepHours: Double? = nil
    var remHours: Double? = nil
    var awakeHours: Double? = nil
    /// ms, from the beat-to-beat series recorded during the sleep window.
    var hrvRMSSD: Double? = nil
    /// ms, Apple's HRV (SDNN) samples during the sleep window.
    var hrvSDNN: Double? = nil
    /// Mean heart rate during the sleep window, not Apple's all-day resting heart rate.
    var sleepingHeartRate: Double? = nil
    var respiratoryRate: Double? = nil
    var wristTemperature: Double? = nil
    /// Percent.
    var oxygenSaturation: Double? = nil
    /// Hours the person lay in bed around this sleep (inBed samples of any source, joined with the
    /// sleep window). Nil when no app wrote inBed.
    var timeInBedHours: Double? = nil
    /// Times awake for at least 3 minutes between falling asleep and waking up.
    var awakenings: Int? = nil
    /// Of those, the ones that lasted at least 15 minutes.
    var longAwakenings: Int? = nil
    /// Percent the heart rate fell from the hour before sleep (or the first 30 minutes of sleep)
    /// to the night's lowest 15-minute heart rate.
    var heartRateDip: Double? = nil
    /// Hours from falling asleep to the night's lowest 15-minute heart rate. Earlier is better.
    var hoursToHeartRateMinimum: Double? = nil
    /// Lowest 15-minute heart rate of the night.
    var minimumHeartRate: Double? = nil
    /// Which measurement this night was made with. Older cached nights have none and are measured again.
    var version: Int? = nil

    static let currentVersion = 2
}

struct RheosWorkout: Codable, Equatable, Identifiable {
    var id: String
    var activity: String
    var start: Date
    var durationMinutes: Double
    var averageHeartRate: Double? = nil
    var activeEnergy: Double? = nil
}

struct RheosSleepInterval: Codable, Equatable, Identifiable {
    var id: String
    var start: Date
    var end: Date
    var stage: String
}

struct RheosBodyInputs: Codable, Equatable {
    var ageYears: Double? = nil
    var weightKg: Double? = nil
    var heightCm: Double? = nil
    var sex: RheosBiologicalSex? = nil
    var bodyFatPercent: Double? = nil
    /// Skeletal muscle when the user typed it. Health can put lean mass here
    /// until the user overrides it. See `muscleComesFromLeanMass`.
    var muscleMassKg: Double? = nil
    var leanMassKg: Double? = nil
    var muscleComesFromLeanMass: Bool = false
    /// Names of fields the user edited. A Health refresh leaves those alone.
    var manualFields: [String] = []
}

struct RheosApplicationLog: Codable, Equatable, Identifiable {
    var id: String { "\(date.timeIntervalSince1970)-\(hour)-\(code.rawValue)" }
    var date: Date
    var applied: Bool
    var code: RheosDecisionCode
    var reason: String
    var hour: Int
    var basal: Double
    var isf: Double
    var carbRatio: Double
    var bandMinimum: Double
    var bandMaximum: Double
}

struct RheosDataset: Codable, Equatable {
    var glucose: [RheosGlucosePoint] = []
    var insulin: [RheosInsulinEvent] = []
    var meals: [RheosMealEvent] = []
    var states: [RheosStatePoint] = []
    var adjustments: [RheosAdjustmentInterval] = []
    var notes: [RheosNote] = []
    var wearableDays: [RheosWearableDay] = []
    var workouts: [RheosWorkout] = []
    var sleep: [RheosSleepInterval] = []
    var body: RheosBodyInputs = RheosBodyInputs()
    var bodyHistory: [RheosBodySnapshot] = []
    /// Latest Autosens ratio and dynamic ISF. Analysis only. It does not widen the band.
    var loopReading: RheosLoopReading? = nil
}

struct RheosStability: Equatable {
    var sampleCount: Int
    var timeInTightRange: Double?
    var timeInRange: Double?
    var coefficientOfVariationPercent: Double?
    var summary: String
}

struct RheosHourlyGlucose: Equatable, Identifiable {
    var id: Int { hour }
    var hour: Int
    var medianMgdl: Double
    var count: Int
}

struct RheosDawnObservation: Equatable {
    var lateMealCount: Int
    var nightsCompared: Int
    var nightsWithRiseOver20: Int
    var medianRiseMgdl: Double?
    var summary: String
}

struct RheosMealOutcome: Equatable, Identifiable {
    var id: String
    var date: Date
    var carbs: Double
    var fat: Double
    var protein: Double
    var note: String
    var presetKey: String
    var delta2h: Double?
    var delta4h: Double?
    var riseAt4am: Double?
    var acknowledged: Bool
}

enum RheosContextMode: String, Codable, CaseIterable, Equatable, Identifiable {
    case showtime
    case urlaub
    case krank
    case fasten
    case sport

    var id: String { rawValue }

    /// Name of the Trio preset the user must already have created with their team.
    /// Rheos never invents a percentage or a glucose target for it.
    var presetName: String {
        switch self {
        case .showtime: return "Showtime"
        case .urlaub: return "Urlaub"
        case .krank: return "Krank"
        case .fasten: return "Fasten"
        case .sport: return "Sport"
        }
    }

    var title: String { presetName }
}

struct RheosContextProposal: Equatable, Identifiable {
    var id: String { mode.rawValue }
    var mode: RheosContextMode
    var reason: String
    var presetName: String
}

struct RheosSignalRelevance: Equatable, Identifiable {
    var id: String { signal }
    var signal: String
    var proposed: Bool
    var reason: String
    var correlation: Double?
    var baselineMAE: Double?
    var modelMAE: Double?
}

struct RheosBodyDraft: Equatable {
    /// Sketch for the diabetes team. The profile hook never reads these numbers.
    var totalDailyDose: Double?
    var basalPerHour: Double?
    var isfMgdlPerUnit: Double?
    var carbGramsPerUnit: Double?
    var summary: String
    var appliedToProfile: Bool = false
}

struct RheosReport: Equatable {
    var stability: RheosStability
    var hourly: [RheosHourlyGlucose]
    var dawn: RheosDawnObservation
    var meals: [RheosMealOutcome]
    var decision: RheosProfileDecision
    var contexts: [RheosInferredContext]
    var mealPresets: [RheosMealPresetLearning]
    var proposals: [RheosContextProposal]
    var signals: [RheosSignalRelevance]
    var body: RheosBodyDraft
}

enum RheosUserConfirmation: Equatable {
    case contextMode(RheosContextMode)
    case mealObservation(id: String)
}

/// Result of an optional announcement. It never delivers insulin and never enables a preset.
enum RheosConfirmationEffect: Equatable {
    case none
    case suggestion(String)
}

struct RheosScheduleValue: Equatable {
    var minutes: Int
    var value: Double
}

enum RheosFactorKind: Equatable {
    case basal
    case isf
    case carbRatio
}

/// How far Rheos may move a factor. On its own Rheos stays within ±30 % of the profile
/// (0.7–1.3). Anything beyond needs a chat proposal the person confirmed, and even then stays inside
/// `absolute` and inside Trio's autosens min/max.
enum RheosCaps {
    static let autonomous: ClosedRange<Double> = 0.7 ... 1.3
    static let absolute: ClosedRange<Double> = 0.5 ... 2.0

    static func needsConfirmation(_ factor: Double) -> Bool {
        !autonomous.contains(factor)
    }

    /// A proposal for the chat when `factor` lies beyond ±30 %. Nil when Rheos may do it alone.
    static func proposal(factor: Double, reason: String, now: Date) -> RheosCapProposal? {
        guard factor.isFinite, needsConfirmation(factor) else { return nil }
        let clamped = min(max(factor, absolute.lowerBound), absolute.upperBound)
        return RheosCapProposal(
            id: "cap-\(Int(now.timeIntervalSince1970))-\(Int((clamped * 100).rounded()))",
            createdAt: now,
            minimum: clamped < 1 ? clamped : nil,
            maximum: clamped > 1 ? clamped : nil,
            reason: String(reason.prefix(300))
        )
    }

    /// The bounds after the person confirmed `proposal`. The band follows the new limit.
    static func applying(_ proposal: RheosCapProposal, to bounds: RheosBounds) -> RheosBounds {
        var copy = bounds
        if let minimum = proposal.minimum {
            copy.confirmedMinimum = minimum
            copy.minimumMultiplier = min(copy.minimumMultiplier, minimum)
        }
        if let maximum = proposal.maximum {
            copy.confirmedMaximum = maximum
            copy.maximumMultiplier = max(copy.maximumMultiplier, maximum)
        }
        return copy.sanitized()
    }

    static func describe(_ proposal: RheosCapProposal) -> String {
        var parts: [String] = []
        if let minimum = proposal.minimum { parts.append("untere Grenze \(RheosChangeLog.number(minimum))") }
        if let maximum = proposal.maximum { parts.append("obere Grenze \(RheosChangeLog.number(maximum))") }
        return parts.joined(separator: ", ")
    }
}

/// A limit beyond ±30 % that Rheos may only use after the person said yes in the chat.
struct RheosCapProposal: Codable, Equatable, Identifiable {
    var id: String
    var createdAt: Date
    var minimum: Double?
    var maximum: Double?
    var reason: String
    /// "open", "confirmed" or "rejected". Nil reads as open.
    var status: String? = nil
    var decidedAt: Date? = nil

    var isOpen: Bool { (status ?? "open") == "open" }
}

/// One applied change for the Protokoll on the iPhone. Old and new values are stored so the change
/// can be undone.
struct RheosChangeRecord: Codable, Equatable, Identifiable {
    var id: String
    var date: Date
    /// "factors", "basalProfile", "limit" or "undo".
    var kind: String
    var what: String
    var old: String
    var new: String
    var reason: String
    var previousFactors: RheosHourlyFactors? = nil
    var newFactors: RheosHourlyFactors? = nil
    /// Basal profile before the change: minutes after midnight and U/h.
    var previousBasalMinutes: [Int]? = nil
    var previousBasalRates: [Double]? = nil
    var previousBounds: RheosBounds? = nil
    var undoable: Bool? = nil
    var undoneAt: Date? = nil
    /// Tuner rows: the `RheosTunerParameter` and its values before and after. Preset rows: the
    /// percent before and after. Nil in older files.
    var parameter: String? = nil
    var previousValue: Double? = nil
    var newValue: Double? = nil
    /// Override, preset and new-preset rows: the Core Data id of the row Rheos wrote, so undo
    /// touches only that row.
    var presetID: String? = nil
    var presetName: String? = nil
}

enum RheosChangeLog {
    static let limit = 500

    static func appending(_ log: [RheosChangeRecord]?, _ record: RheosChangeRecord) -> [RheosChangeRecord] {
        var copy = log ?? []
        copy.append(record)
        if copy.count > limit { copy.removeFirst(copy.count - limit) }
        return copy
    }

    static func materiallyDifferent(_ old: RheosHourlyFactors, _ new: RheosHourlyFactors, threshold: Double = 0.005) -> Bool {
        func differs(_ a: [Double], _ b: [Double]) -> Bool {
            guard a.count == b.count else { return true }
            return zip(a, b).contains { abs($0 - $1) > threshold }
        }
        return differs(old.basal, new.basal) || differs(old.isf, new.isf) || differs(old.carbRatio, new.carbRatio)
    }

    /// What changed, and the means before and after, for one Protokoll row.
    static func describe(old: RheosHourlyFactors, new: RheosHourlyFactors) -> (what: String, old: String, new: String) {
        let rows: [(String, [Double], [Double])] = [
            ("Basal", old.basal, new.basal),
            ("ISF", old.isf, new.isf),
            ("KH-Faktor", old.carbRatio, new.carbRatio)
        ]
        var names: [String] = []
        var before: [String] = []
        var after: [String] = []
        for (name, a, b) in rows {
            let changed = a.count != b.count || zip(a, b).contains { abs($0 - $1) > 0.005 }
            guard changed else { continue }
            names.append(name)
            before.append("\(name) ×\(number(mean(a)))")
            after.append("\(name) ×\(number(mean(b)))")
        }
        if names.isEmpty { return ("Rheos-Faktoren", "unverändert", "unverändert") }
        return ("Rheos-Faktoren: " + names.joined(separator: ", "), before.joined(separator: " · "), after.joined(separator: " · "))
    }

    /// Only the newest change of a kind can be undone; older ones were overtaken by it.
    static func canUndo(_ record: RheosChangeRecord, in log: [RheosChangeRecord]) -> Bool {
        guard record.undoable == true, record.undoneAt == nil, record.kind != "undo" else { return false }
        let newest = log.last { $0.kind == record.kind && $0.undoneAt == nil }
        return newest?.id == record.id
    }

    static func mean(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 1 }
        return values.reduce(0, +) / Double(values.count)
    }

    static func number(_ value: Double) -> String {
        String(format: "%.2f", value).replacingOccurrences(of: ".", with: ",")
    }
}

/// What Rheos learned about one preset while it ran: glucose and insulin during its runs. These
/// stats stay apart from the base learning, which leaves override periods out.
struct RheosPresetOutcome: Codable, Equatable, Identifiable {
    var id: String { key }
    /// `RheosPresetMeaning.Concept` raw value, or the folded name for other presets.
    var key: String
    var name: String
    var runs: Int
    var hours: Double
    /// Percent of readings 70–180 mg/dL.
    var timeInRange: Double?
    /// Percent of readings under 70 mg/dL.
    var lowPercent: Double?
    /// Separate stretches under 70 mg/dL.
    var lows: Int
    var meanGlucose: Double?
    /// All insulin during the runs, U/h.
    var insulinPerHour: Double?
    /// Automatic insulin (basal, temp basal, SMB) during the runs against the same clock hours on
    /// ordinary days. 1.3 means 30 % more.
    var insulinNeedRatio: Double?
    var updatedAt: Date
}

/// Sustained resistance and the illness early warning taken together (`RheosResistanceCheck`).
struct RheosResistance: Codable, Equatable {
    var date: Date
    /// mg/dL the glucose ran above the loop's own forecast, against what is usual for this person.
    var aboveForecast: Double?
    /// Automatic insulin of the last hours against the same hours on ordinary days.
    var insulinRatio: Double?
    var sustained: Bool
    var illnessSignals: Int
    var illnessFlagged: Bool
    /// Several signals point to an illness. Base learning holds still while this is true.
    var likely: Bool
    var line: String
}

/// Preset names by meaning: „krank“, „Grippe“ and „sick“ all find the preset „Krank“. Folding
/// ignores case and diacritics. An exact name always wins over a meaning.
enum RheosPresetMeaning {
    enum Concept: String, CaseIterable {
        case krank
        case sport
        case auftritte

        var presetName: String {
            switch self {
            case .krank: return "Krank"
            case .sport: return "Sport"
            case .auftritte: return "Auftritte"
            }
        }
    }

    static let synonyms: [Concept: [String]] = [
        .krank: ["krank", "erkältet", "grippe", "fieber", "infekt", "sick"],
        .sport: [
            "sport", "wandern", "wander", "wanderung", "wanderschaft", "radfahren", "radtour", "laufen", "joggen",
            "training", "workout"
        ],
        .auftritte: ["auftritt", "auftritte", "gig", "konzert", "show", "showtime", "bühne"]
    ]

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "de_DE"))
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func tokens(_ text: String) -> [String] {
        fold(text).components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
    }

    /// The meaning of a name, nil when none of the words is known.
    static func concept(of name: String) -> Concept? {
        let words = tokens(name)
        guard !words.isEmpty else { return nil }
        for concept in Concept.allCases {
            let known = (synonyms[concept] ?? []).map(fold)
            for word in words {
                if known.contains(word) { return concept }
                // „Erkältung“, „Sporttag“, „Trainingslauf“: a long stem is enough.
                if known.contains(where: { $0.count >= 5 && word.hasPrefix($0) }) { return concept }
                if concept == .krank, word.hasPrefix("erkalt") { return concept }
            }
        }
        return nil
    }

    static func sameName(_ candidate: String, _ requested: String) -> Bool {
        fold(candidate) == fold(requested)
    }

    /// Exact name first, then the same name ignoring case and diacritics, then the same meaning.
    static func best<T>(in items: [T], name: String, key: (T) -> String?) -> T? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = items.first(where: { key($0)?.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed }) {
            return exact
        }
        if let folded = items.first(where: { key($0).map { sameName($0, trimmed) } ?? false }) {
            return folded
        }
        guard let wanted = concept(of: trimmed) else { return nil }
        return items.first { key($0).flatMap(concept(of:)) == wanted }
    }

    /// Rheos announcement kinds that stand for a preset.
    static func concept(forKind kind: String) -> Concept? {
        switch kind {
        case "krank": return .krank
        case "sport": return .sport
        case "showtime", "auftritt", "auftritte": return .auftritte
        default: return concept(of: kind)
        }
    }
}

// MARK: - Chat action cards, preset suggestions and the settings tuner

/// What a chat card does on „Bestätigen“. The app builds the execution from the card's fields;
/// text from a language model never runs anything. No kind can give a bolus.
enum RheosChatActionKind: String {
    /// Start a time-boxed Trio override (50–130 %, at most 72 h).
    case startOverride = "override"
    /// Change the percent of a saved override preset.
    case presetAdjust
    /// Save a new override preset from a pattern that repeats.
    case presetNew
    /// A tuner step beyond ±30 % of the value the tuner started from.
    case tunerLimit
    /// Dynamic ISF formula: sigmoid or logarithmic. Only ever through a card.
    case formula
}

/// A proposal in the Rheos chat with „Bestätigen“ and „Abbrechen“.
struct RheosChatAction: Codable, Equatable, Identifiable {
    var id: String
    var createdAt: Date
    /// `RheosChatActionKind` raw value.
    var kind: String
    var title: String
    var detail: String
    var presetName: String? = nil
    /// `RheosPresetLearning.key(for:)` of the preset, so a declined proposal is not repeated.
    var presetKey: String? = nil
    var percent: Double? = nil
    var oldPercent: Double? = nil
    var minutes: Double? = nil
    var ends: Date? = nil
    /// Tuner and formula cards: `RheosTunerParameter` raw value and the values.
    var parameter: String? = nil
    var oldValue: Double? = nil
    var newValue: Double? = nil
    var reason: String? = nil
    /// "open", "confirmed" or "cancelled". Nil reads as open.
    var status: String? = nil
    var decidedAt: Date? = nil
    var result: String? = nil

    var isOpen: Bool { (status ?? "open") == "open" }

    /// Override cards are about now and go stale after six hours; the others after a week.
    func isCurrent(now: Date) -> Bool {
        guard isOpen else { return false }
        if let ends, ends <= now { return false }
        let lifetime: TimeInterval = kind == RheosChatActionKind.startOverride.rawValue ? 6 * 3600 : 7 * 86400
        return now.timeIntervalSince(createdAt) < lifetime
    }
}

/// A saved override preset as the suggestions see it.
struct RheosPresetInfo: Equatable {
    var name: String
    var percent: Double
}

/// The Trio settings the tuner may move, each in small steps inside Trio's own picker range.
enum RheosTunerParameter: String, CaseIterable {
    case maxSMBMinutes
    case maxUAMMinutes
    case smbDeliveryRatio
    case threshold
    case adjustmentFactor
    case adjustmentFactorSigmoid
    /// 1 = sigmoid, 0 = logarithmic. Never moved by the tuner on its own.
    case sigmoid

    var title: String {
        switch self {
        case .maxSMBMinutes: return "Max SMB-Minuten"
        case .maxUAMMinutes: return "Max UAM-SMB-Minuten"
        case .smbDeliveryRatio: return "SMB-Abgabeanteil"
        case .threshold: return "Sicherheitsschwelle"
        case .adjustmentFactor: return "Dynamic-ISF-Faktor"
        case .adjustmentFactorSigmoid: return "Dynamic-ISF-Faktor (Sigmoid)"
        case .sigmoid: return "Dynamic-ISF-Formel"
        }
    }

    var step: Double {
        switch self {
        case .maxSMBMinutes, .maxUAMMinutes: return 5
        case .smbDeliveryRatio, .adjustmentFactor, .adjustmentFactorSigmoid: return 0.05
        case .threshold: return 2
        case .sigmoid: return 1
        }
    }

    /// Trio's picker limits (`PickerSettingsProvider`).
    var range: ClosedRange<Double> {
        switch self {
        case .maxSMBMinutes, .maxUAMMinutes: return 15 ... 180
        case .smbDeliveryRatio: return 0.3 ... 0.7
        case .threshold: return 60 ... 120
        case .adjustmentFactor: return 0.3 ... 3.0
        case .adjustmentFactorSigmoid: return 0.1 ... 2.0
        case .sigmoid: return 0 ... 1
        }
    }

    var decimals: Int {
        switch self {
        case .maxSMBMinutes, .maxUAMMinutes, .threshold, .sigmoid: return 0
        case .smbDeliveryRatio, .adjustmentFactor, .adjustmentFactorSigmoid: return 2
        }
    }

    /// A higher value gives more insulin, except for the threshold, where a lower one does.
    var higherGivesMoreInsulin: Bool { self != .threshold }

    func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return range.lowerBound }
        let factor = decimals == 0 ? 1.0 : 100.0
        let rounded = (value * factor).rounded() / factor
        return min(max(rounded, range.lowerBound), range.upperBound)
    }

    func format(_ value: Double) -> String {
        switch self {
        case .maxSMBMinutes, .maxUAMMinutes: return String(format: "%.0f min", value)
        case .threshold: return String(format: "%.0f mg/dL", value)
        case .sigmoid: return value >= 0.5 ? "Sigmoid" : "logarithmisch"
        case .smbDeliveryRatio, .adjustmentFactor, .adjustmentFactorSigmoid: return RheosChangeLog.number(value)
        }
    }
}

/// One tuner change and how it went.
struct RheosTunerChange: Codable, Equatable, Identifiable {
    var id: String
    /// `RheosTunerParameter` raw value.
    var parameter: String
    var old: Double
    var new: Double
    var date: Date
    var reason: String
    /// True when the new value gives more insulin than the old one.
    var moreInsulin: Bool
    /// The three days before the change, to compare with.
    var beforeTIR: Double? = nil
    var beforeLowPercent: Double? = nil
    var beforePostSMBLowsPerDay: Double? = nil
    /// "pending", "kept", "reverted", "autoReverted", "undone" or "overridden".
    var outcome: String? = nil
    var decidedAt: Date? = nil
    var note: String? = nil
}

/// The tuner's memory: the value each parameter had when the tuner first moved it (the ±30 % cap
/// is measured from there), the change under evaluation and the day of the last change.
struct RheosTunerState: Codable, Equatable {
    var baselines: [String: Double]? = nil
    var pending: RheosTunerChange? = nil
    /// yyyy-MM-dd of the last change or revert. At most one per day.
    var lastChangeDay: String? = nil
    var history: [RheosTunerChange]? = nil
    var lastLine: String? = nil
}

/// Glucose outcome of a window for the tuner.
struct RheosTunerMetrics: Equatable {
    var readings: Int
    var days: Double
    var timeInRange: Double
    var lowPercent: Double
    var highPercent: Double
    /// Separate lows under 70 mg/dL with an SMB in the three hours before.
    var postSMBLows: Int

    var postSMBLowsPerDay: Double { days > 0 ? Double(postSMBLows) / days : 0 }
}
