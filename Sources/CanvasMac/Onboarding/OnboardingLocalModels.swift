import Base
import Decide
import Foundation
import Runtime

/// Found by asking each runtime's usual port, one second each.
struct LocalModel: Identifiable, Equatable, Sendable {
    enum Host: String, Sendable { case ollama, mlx, llama }

    let runtime: Host
    let name: String
    let baseURL: String

    var id: String { "\(runtime.rawValue):\(name)" }

    var detail: String {
        switch runtime {
        case .ollama: "Ollama"
        case .mlx: "MLX"
        case .llama: "llama.cpp"
        }
    }
}

enum LocalModelProbe {
    static let timeout: TimeInterval = 1

    static func scan() async -> [LocalModel] {
        async let ollama = ollamaModels()
        async let on8080 = openAIModels(port: 8080)
        async let on8081 = openAIModels(port: 8081)
        let (ollamaFound, first, second) = await (ollama, on8080, on8081)

        var models = ollamaFound ?? []
        // 8080 is both mlx-lm's and llama-server's default; llama-server says `owned_by: llamacpp`.
        var llamaOn8080 = false
        if let first {
            llamaOn8080 = first.isLlama
            let runtime: LocalModel.Host = first.isLlama ? .llama : .mlx
            models += first.ids.map { LocalModel(runtime: runtime, name: $0, baseURL: "http://localhost:8080/v1") }
        }
        if let second, !llamaOn8080 {
            models += second.ids.map { LocalModel(runtime: .llama, name: $0, baseURL: "http://localhost:8081/v1") }
        }
        return models
    }

    private static func ollamaModels() async -> [LocalModel]? {
        guard let json = await getJSON("http://localhost:11434/api/tags"),
              let list = json["models"] as? [[String: Any]] else { return nil }
        return list.compactMap { entry in
            guard let name = entry["name"] as? String else { return nil }
            return LocalModel(runtime: .ollama, name: name, baseURL: "http://localhost:11434/v1")
        }
    }

    private static func openAIModels(port: Int) async -> (ids: [String], isLlama: Bool)? {
        guard let json = await getJSON("http://localhost:\(port)/v1/models"),
              let list = json["data"] as? [[String: Any]] else { return nil }
        let ids = list.compactMap { $0["id"] as? String }
        let llama = list.contains { ($0["owned_by"] as? String)?.lowercased().contains("llama") == true }
        return (ids, llama)
    }

    private static func getJSON(_ address: String) async -> [String: Any]? {
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

/// The routes are set by the mode stop's preset; this fills host, model and key.
@MainActor
enum LocalThinking {
    /// System One URLs are posted as stored, so the base gets `/systemone`.
    static func systemOneURL(for base: String) -> String {
        let trimmed = base.trimmingCharacters(in: CharacterSet(charactersIn: "/ ").union(.whitespacesAndNewlines))
        return trimmed.hasSuffix("/systemone") ? trimmed : trimmed + "/systemone"
    }

    static func use(baseURL: String, model: String, key: String) throws {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        // A key saved for one host is never sent to another.
        let savedBase = AppSettings.current.authoringEndpointBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedSystemOne = SystemOneConfiguration.current.customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if savedBase != base { try EndpointKey(lane: .authoring).clear() }
        if savedSystemOne != systemOneURL(for: base) { try SystemOneKey(lane: .custom).clear() }
        AppSettings.write([
            SettingsRow(.authoringLLM, "authoringEndpointBaseURL", base),
            SettingsRow(.authoringLLM, "authoringModel", model),
            // Empty: the spoken turn shares the islands host and key.
            SettingsRow(.voiceLLM, "voiceEndpointBaseURL", ""),
            SettingsRow(.voiceLLM, "voiceEndpointModel", model),
            SettingsRow(.agent, DecisionRoute.endpointKey, systemOneURL(for: base)),
            SettingsRow(.agent, DecisionRoute.modelKey, model),
        ])
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            try EndpointKey(lane: .authoring).save(key)
            try SystemOneKey(lane: .custom).save(key)
        }
    }

    /// `conversation` alone decides pass or fail: decision making falls back to it on hosts without `/systemone`.
    struct TestResult: Equatable {
        let conversation: SystemOneConnectionCheck.Outcome
        let decisions: SystemOneConnectionCheck.Outcome?

        var passed: Bool {
            if case .success = conversation { return true }
            return false
        }

        var decisionsLine: String? {
            guard passed, let decisions else { return nil }
            switch decisions {
            case .success: return "Decision making: served here too."
            case .failure: return "Decision making: not served here; the conversation model decides instead."
            }
        }
    }

    static func test(baseURL: String, model: String, key: String) async -> TestResult {
        let typedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let conversation = await chatCompletionsCheck(baseURL: baseURL, model: typedModel, key: typedKey)
        guard case .success = conversation else { return TestResult(conversation: conversation, decisions: nil) }
        guard let endpoint = SystemOneRoute.resolve(
            route: .ownEndpoint, customEndpoint: systemOneURL(for: baseURL),
            customModel: typedModel, customKey: typedKey.isEmpty ? nil : typedKey)
        else {
            return TestResult(conversation: conversation, decisions: .failure("Decision making could not be checked."))
        }
        return TestResult(conversation: conversation, decisions: await SystemOneConnectionCheck.run(endpoint: endpoint))
    }

    /// The body is not read: an empty completion still counts as reachable.
    private static func chatCompletionsCheck(baseURL: String, model: String, key: String) async
        -> SystemOneConnectionCheck.Outcome {
        guard !model.isEmpty else { return .failure("Enter the model id.") }
        let url: URL
        do {
            url = try CustomEndpoint.chatCompletions(base: baseURL)
        } catch {
            return .failure("The URL must start with https:// (or http:// for localhost).")
        }
        guard !key.isEmpty || CustomEndpoint.isLocal(base: baseURL) else {
            return .failure("Enter the API key for this host.")
        }
        var request = URLRequest(url: url, timeoutInterval: SystemOneConnectionCheck.timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        let body: [String: Any] = [
            "model": model,
            "messages": [["role": "user", "content": "Hi"]],
            "max_tokens": 1,
            "stream": false,
        ]
        request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = SystemOneConnectionCheck.timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let startedAt = Date()
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                let text = String(decoding: data.prefix(200), as: UTF8.self)
                return .failure("The endpoint returned HTTP \(status)." + (text.isEmpty ? "" : " \(text)"))
            }
            return .success(milliseconds: Int(Date().timeIntervalSince(startedAt) * 1_000))
        } catch let error as URLError where error.code == .timedOut {
            return .failure("No answer within \(Int(SystemOneConnectionCheck.timeout)) seconds.")
        } catch {
            return .failure("The request failed: \(error.localizedDescription)")
        }
    }
}
