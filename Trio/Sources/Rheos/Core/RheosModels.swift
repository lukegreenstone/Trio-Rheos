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
        return copy
    }

    /// Intersection of the configured band with Trio's current autosens window.
    func effectiveRange(autosensMin: Double, autosensMax: Double) -> ClosedRange<Double> {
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
