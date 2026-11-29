import Foundation

/// One Rheos row the phone sends to the watch. Confirming it stores a note.
/// It does not contain an insulin amount.
struct RheosWatchSuggestionLine: Equatable, Codable, Identifiable {
    var id: String
    var kind: String
    var title: String
    var note: String
}

struct RheosWatchSnapshot: Equatable {
    var mode: String
    var suggestions: [RheosWatchSuggestionLine]
    var chatReply: String
    var recovery: RheosWatchRecovery? = nil
}

/// Today's recovery for the watch. Only the scores and one short line; the phone computes them,
/// and no Health samples or baselines go over WatchConnectivity.
struct RheosWatchRecovery: Equatable {
    var score: Int?
    var sleepScore: Int?
    /// Several signals point to a possible illness (`RheosIllness`). Shown as a question only.
    var illness: Bool
    var line: String

    static func make(day: RheosWearableDay?, illness: RheosIllness.Warning?) -> RheosWatchRecovery? {
        let score = day?.recoveryScore.map { Int($0.rounded()) }
        let sleep = day?.sleepScore.map { Int($0.rounded()) }
        let flagged = illness?.flagged == true
        guard score != nil || sleep != nil || flagged else { return nil }
        var parts: [String] = []
        if let score { parts.append("Erholung \(score)/100") }
        if let sleep { parts.append("Schlaf \(sleep)") }
        let line = flagged ? RheosIllness.message : parts.joined(separator: " · ")
        return RheosWatchRecovery(score: score, sleepScore: sleep, illness: flagged, line: String(line.prefix(120)))
    }

    /// Plist-safe dictionary for `WatchMessageKeys.rheosRecovery`.
    var payload: [String: Any] {
        var result: [String: Any] = ["illness": illness, "line": line]
        if let score { result["score"] = score }
        if let sleepScore { result["sleep"] = sleepScore }
        return result
    }
}

enum RheosWatchCatalog {
    static func lines(care: RheosCareReport?, chat: [RheosChatSuggestion], limit: Int = 6) -> [RheosWatchSuggestionLine] {
        var lines: [RheosWatchSuggestionLine] = []
        if let patch = care?.patchCheck, !patch.isEmpty {
            lines.append(RheosWatchSuggestionLine(id: "care-patch", kind: "note", title: "Pflaster", note: clip(patch)))
        }
        if let hypo = care?.hypoSuggestion, !hypo.isEmpty {
            lines.append(RheosWatchSuggestionLine(id: "care-hypo", kind: "note", title: "Hypo", note: clip(hypo)))
        }
        if let alcohol = care?.alcohol, !alcohol.isEmpty {
            lines.append(RheosWatchSuggestionLine(id: "care-alcohol", kind: "note", title: "Alkohol", note: clip(alcohol)))
        }
        for suggestion in chat where RheosWatchMessages.allowedKinds.contains(suggestion.kind) {
            lines.append(RheosWatchSuggestionLine(
                id: suggestion.id,
                kind: suggestion.kind,
                title: suggestion.kind,
                note: clip(suggestion.text)
            ))
        }
        return Array(lines.prefix(limit))
    }

    static func clip(_ text: String) -> String {
        String(text.prefix(180))
    }
}

enum RheosWatchAction: Equatable {
    case silence(minutes: Int, style: AlarmSilenceStyle?)
    /// Stores a note. A preset kind („sport“, „krank“ …) is only noted, never started.
    case confirm(kind: String, note: String, suggestionID: String?)
    /// The watch asked, after its own confirmation dialog, to start the saved preset for this kind.
    case startPreset(kind: String, note: String, suggestionID: String?)
    case reject(kind: String, note: String, suggestionID: String?)
    case chat(String)
}

struct RheosWatchFields: Equatable {
    var snoozeMinutes: Int?
    var snoozeStyle: String?
    var decision: String?
    var kind: String?
    var note: String?
    var suggestionID: String?
    var chat: String?
    var containsBolusOrCarbs: Bool = false
}

enum RheosWatchMessages {
    /// Kinds a watch tap is allowed to store. There is no bolus kind.
    static let allowedKinds: Set<String> = [
        "sport", "urlaub", "krank", "fasten", "showtime", "meal", "alcohol", "snack", "note", "stress",
        "uam-meal", "uam-late", "uam-other", "uam-speech", "absorption", "night"
    ]

    /// Kinds that stand for a saved Trio preset. Only `startPresetDecision` may start one.
    static let presetKinds: Set<String> = ["sport", "showtime", "krank"]
    /// `rheosDecision` value the watch sends only from its explicit „Preset starten“ confirmation.
    static let startPresetDecision = "start-preset"

    static func action(_ fields: RheosWatchFields) -> RheosWatchAction? {
        if fields.containsBolusOrCarbs { return nil }
        if let minutes = fields.snoozeMinutes {
            let style = fields.snoozeStyle.flatMap(AlarmSilenceStyle.init(rawValue:))
            return .silence(minutes: AlarmSilencePolicy.clampedMinutes(minutes), style: style)
        }
        if let decision = fields.decision, let kind = fields.kind, allowedKinds.contains(kind) {
            let note = String((fields.note ?? "").prefix(240))
            let identifier = fields.suggestionID.flatMap { $0.isEmpty ? nil : String($0.prefix(80)) }
            if decision == "confirm" {
                return .confirm(kind: kind, note: note, suggestionID: identifier)
            }
            if decision == startPresetDecision, presetKinds.contains(kind) {
                return .startPreset(kind: kind, note: note, suggestionID: identifier)
            }
            if decision == "reject" {
                return .reject(kind: kind, note: note, suggestionID: identifier)
            }
        }
        if let chat = fields.chat {
            let trimmed = chat.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            return .chat(String(trimmed.prefix(240)))
        }
        return nil
    }

    /// Watch confirmations never carry a dose. Bolus stays on Trio's watch bolus request.
    static func changesInsulin(_: RheosWatchAction) -> Bool {
        false
    }
}
