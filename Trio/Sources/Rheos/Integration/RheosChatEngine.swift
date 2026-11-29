import Foundation
import Swinject

struct RheosChatResult: Equatable {
    var text: String
    var suggestions: [RheosChatSuggestion]
    var source: String
}

enum RheosChatEngine {
    static func reply(
        question: String,
        report: RheosReport,
        resolver: Resolver,
        settingsNote: String = ""
    ) async -> RheosChatResult {
        let prompt = prompt(question: question, report: report, settingsNote: settingsNote)
        var cloudFailure = ""
        if RheosCloudPolicy.allowsCloud() {
            let outcome = await RheosCloudChat.replyWithTools(prompt: prompt, resolver: resolver)
            if case let .success(text, model) = outcome {
                return packaged(text, source: RheosCloudChat.sourceName(model: model))
            }
            if case let .failure(message) = outcome {
                cloudFailure = message
            }
        }
        #if canImport(FoundationModels)
        if #available(iOS 26, *) {
            do {
                let text = try await RheosFoundationChat.reply(prompt: prompt)
                let prefix = cloudFailure.isEmpty ? "" : cloudFailure + " Apple hat geantwortet.\n\n"
                return packaged(prefix + text, source: "Apple auf dem Gerät")
            } catch {
                debug(.default, "Rheos Apple chat model unavailable")
            }
        }
        #endif
        let local = RheosChatStub.reply(question: question, report: report, settingsNote: settingsNote)
        let text = cloudFailure.isEmpty ? local : cloudFailure + "\n\n" + local
        return packaged(text, source: "lokal")
    }

    /// Trio's scheduled basal per clock hour (U/h, mean of the hour), for the delivered-basal tool.
    static func scheduledBasal(resolver: Resolver) -> [Double] {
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

    static func packaged(_ text: String, source: String) -> RheosChatResult {
        RheosChatResult(text: text, suggestions: RheosChatParser.suggestions(in: text), source: source)
    }

    static func prompt(question: String, report: RheosReport, settingsNote: String = "") -> String {
        let contexts = report.contexts.map { "\($0.title): \($0.summary)" }.joined(separator: "\n")
        let presets = report.mealPresets.map(\.suggestion).joined(separator: "\n")
        return """
        \(RheosChatParser.instructions())

        Bericht:
        \(report.stability.summary)
        \(report.decision.reason)
        \(report.dawn.summary)
        \(contexts)
        \(presets)

        Trio-Einstellungen, nur gelesen:
        \(settingsNote)

        Frage: \(question)
        """
    }
}

#if canImport(FoundationModels)
import FoundationModels

@available(iOS 26, *)
enum RheosFoundationChat {
    static func reply(prompt: String) async throws -> String {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            throw CancellationError()
        }
        let session = LanguageModelSession(instructions: RheosChatParser.instructions())
        let response = try await session.respond(to: prompt)
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw CancellationError() }
        return text
    }
}
#endif

enum RheosCloudOutcome: Equatable {
    case success(text: String, model: String)
    case failure(String)
}

/// The raw assistant message, so a tool call can be answered.
enum RheosCloudMessage {
    case message([String: Any], model: String)
    case failure(String)
}

enum RheosCloudChat {
    static let keychainKey = "rheos.llm.apiKey"
    static let baseURLKey = "rheos.llm.baseURL"
    static let modelKey = "rheos.llm.model"
    static let defaultBaseURL = "https://api.x.ai/v1"
    static let defaultModel = "grok-4.7"
    static let previousBaseURL = "https://api.openai.com/v1"
    static let previousModel = "gpt-4o-mini"
    static let requestTimeout: TimeInterval = 120
    /// Meal estimates give up after this; the caller then uses Apple on the device or the local grams.
    static let mealTimeout: TimeInterval = 9
    static let mealMaxTokens = 400
    static let xaiHost = "api.x.ai"
    static let xaiNoReasoningEffortKey = "rheos.llm.xaiNoReasoningEffort"
    /// Hard 9 s limit for the whole meal request, not only between packets.
    static let mealSession: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = mealTimeout
        configuration.timeoutIntervalForResource = mealTimeout
        return URLSession(configuration: configuration)
    }()

    static func sourceName(model: String) -> String {
        if model.lowercased().contains("grok") { return "Grok" }
        return "Cloud \(model)"
    }

    /// True only when the user already stored the old OpenAI pair. Those values stay.
    static func showsPreviousOpenAIChoice(defaults: UserDefaults = .standard) -> Bool {
        let base = defaults.string(forKey: baseURLKey) ?? ""
        let model = defaults.string(forKey: modelKey) ?? ""
        return base.contains("api.openai.com") && model == previousModel
    }

    static func saveEndpoint(base: String, model: String, defaults: UserDefaults = .standard) {
        saveBase(base, defaults: defaults)
        saveModel(model, defaults: defaults)
    }

    /// Writes one field only when it actually changed, so loading the screen cannot replace the other field.
    static func saveBase(_ value: String, defaults: UserDefaults = .standard) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let stored = defaults.string(forKey: baseURLKey) ?? ""
        guard trimmed != stored else { return }
        defaults.set(trimmed, forKey: baseURLKey)
    }

    static func saveModel(_ value: String, defaults: UserDefaults = .standard) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let stored = defaults.string(forKey: modelKey) ?? ""
        guard trimmed != stored else { return }
        defaults.set(trimmed, forKey: modelKey)
    }

    static func reply(prompt: String, resolver: Resolver) async -> RheosCloudOutcome {
        let body: [String: Any] = [
            "messages": [
                ["role": "system", "content": RheosChatParser.instructions()],
                ["role": "user", "content": prompt]
            ]
        ]
        return await perform(extra: body, resolver: resolver)
    }

    /// Chat with read-only data tools (`RheosChatTools`). The model may call tools in up to four
    /// rounds; every result is a short text table from the Rheos data on this iPhone. An endpoint
    /// that rejects tools (HTTP 400 or 422) gets the plain request instead.
    static func replyWithTools(prompt: String, resolver: Resolver) async -> RheosCloudOutcome {
        let dataset = RheosStore.shared.loadDataset()
        let decision = RheosStore.shared.loadDecision()
        let basal = RheosChatEngine.scheduledBasal(resolver: resolver)
        var messages: [[String: Any]] = [
            ["role": "system", "content": RheosChatParser.instructions() + "\n" + RheosChatTools.guidance],
            ["role": "user", "content": prompt]
        ]
        for _ in 0 ..< 4 {
            let outcome = await performMessage(
                extra: ["messages": messages, "tools": RheosChatTools.definitions, "tool_choice": "auto"],
                resolver: resolver
            )
            switch outcome {
            case let .failure(text):
                if text.contains("HTTP 400") || text.contains("HTTP 422") {
                    return await reply(prompt: prompt, resolver: resolver)
                }
                return .failure(text)
            case let .message(message, model):
                guard let calls = message["tool_calls"] as? [[String: Any]], !calls.isEmpty else {
                    guard let content = RheosCloudContent.text(from: message["content"]) else {
                        return .failure("\(sourceName(model: model)): leere Antwort.")
                    }
                    return .success(text: content, model: model)
                }
                messages.append(message)
                for call in calls {
                    let function = call["function"] as? [String: Any]
                    let result = RheosChatTools.run(
                        name: function?["name"] as? String ?? "",
                        arguments: function?["arguments"] as? String ?? "{}",
                        dataset: dataset,
                        decision: decision,
                        scheduledBasal: basal
                    )
                    messages.append(["role": "tool", "tool_call_id": call["id"] as? String ?? "", "content": result])
                }
            }
        }
        return await reply(prompt: prompt, resolver: resolver)
    }

    static func perform(extra: [String: Any], resolver: Resolver, meal: Bool = false) async -> RheosCloudOutcome {
        switch await performMessage(extra: extra, resolver: resolver, meal: meal) {
        case let .failure(text):
            return .failure(text)
        case let .message(message, model):
            guard let content = RheosCloudContent.text(from: message["content"]) else {
                return .failure("\(sourceName(model: model)): leere Antwort.")
            }
            return .success(text: content, model: model)
        }
    }

    /// True when the endpoint is xAI's own API (meal extras are only sent there).
    static func isXAI(base: String) -> Bool {
        URL(string: base)?.host?.lowercased() == xaiHost
    }

    /// Meal requests to api.x.ai: compact JSON system prompt, low reasoning effort and a token cap.
    /// Other endpoints get the body unchanged.
    static func mealPayload(_ payload: [String: Any], reasoningEffort: Bool) -> [String: Any] {
        var adjusted = payload
        var messages = (payload["messages"] as? [[String: Any]]) ?? []
        messages.removeAll { ($0["role"] as? String) == "system" }
        messages.insert(["role": "system", "content": RheosMealText.compactSystem], at: 0)
        adjusted["messages"] = messages
        adjusted["max_tokens"] = mealMaxTokens
        if reasoningEffort {
            adjusted["reasoning_effort"] = "low"
        }
        return adjusted
    }

    static func performMessage(extra: [String: Any], resolver: Resolver, meal: Bool = false) async -> RheosCloudMessage {
        guard let keychain = resolver.resolve(Keychain.self) else {
            return .failure("Grok: der Schlüsselbund ist nicht erreichbar.")
        }
        guard let key = try? keychain.getValue(String.self, forKey: keychainKey).get(), !key.isEmpty else {
            return .failure("Grok: kein API-Schlüssel im Schlüsselbund.")
        }
        var base = UserDefaults.standard.string(forKey: baseURLKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if base.isEmpty { base = defaultBaseURL }
        while base.hasSuffix("/") { base.removeLast() }
        var model = UserDefaults.standard.string(forKey: modelKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if model.isEmpty { model = defaultModel }
        let name = sourceName(model: model)
        guard let url = URL(string: base + "/chat/completions") else {
            return .failure("\(name): die Basis-URL ist ungültig.")
        }
        let timeout = meal ? mealTimeout : requestTimeout
        let session = meal ? mealSession : URLSession.shared
        let xaiMeal = meal && isXAI(base: base)
        var payload = extra
        payload["model"] = model
        // An xAI model that rejects reasoning_effort is remembered and asked again once without it.
        var sendsReasoningEffort = xaiMeal && !UserDefaults.standard.bool(forKey: xaiNoReasoningEffortKey)
        var downloaded: (Data, URLResponse)?
        for _ in 0 ..< 2 {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = timeout
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let body = xaiMeal ? mealPayload(payload, reasoningEffort: sendsReasoningEffort) : payload
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            let attempt: (Data, URLResponse)
            do {
                attempt = try await session.data(for: request)
            } catch {
                let timedOut = (error as? URLError)?.code == .timedOut
                debug(.default, "Rheos cloud request failed, meal=\(meal), timeout=\(timedOut)")
                if timedOut {
                    return .failure("\(name): Zeitüberschreitung nach \(Int(timeout)) Sekunden.")
                }
                return .failure("\(name): keine Verbindung.")
            }
            if sendsReasoningEffort,
               let http = attempt.1 as? HTTPURLResponse,
               http.statusCode == 400,
               (String(data: attempt.0, encoding: .utf8) ?? "").lowercased().contains("reasoning")
            {
                debug(.default, "Rheos xAI meal: model rejects reasoning_effort, asking again without it")
                UserDefaults.standard.set(true, forKey: xaiNoReasoningEffortKey)
                sendsReasoningEffort = false
                continue
            }
            downloaded = attempt
            break
        }
        guard let downloaded else {
            return .failure("\(name): keine Antwort.")
        }
        let (data, response) = downloaded
        guard let http = response as? HTTPURLResponse else {
            return .failure("\(name): keine HTTP-Antwort.")
        }
        guard (200 ... 299).contains(http.statusCode) else {
            debug(.default, "Rheos cloud HTTP \(http.statusCode)")
            return .failure(httpFailure(name: name, status: http.statusCode, data: data))
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any] else {
            return .failure("\(name): leere Antwort.")
        }
        return .message(message, model: model)
    }

    static func httpFailure(name: String, status: Int, data: Data) -> String {
        if status == 401 || status == 403 {
            return "\(name): \(status), Schlüssel ungültig."
        }
        let raw = String(data: data, encoding: .utf8) ?? ""
        let clipped = String(raw.replacingOccurrences(of: "\n", with: " ").prefix(160))
        if clipped.isEmpty { return "\(name): HTTP \(status)." }
        return "\(name): HTTP \(status), \(clipped)"
    }
}
