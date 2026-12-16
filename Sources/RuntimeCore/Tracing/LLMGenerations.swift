import Base
import Foundation
import Synchronization

/// For calls that skip Bicycle Cloud, which reports its own. The hot path only appends raw lines
/// under a lock; parsing runs on a utility queue after the call ends.
public enum LLMGenerations {
    private struct Call: @unchecked Sendable {
        let started: Date
        let component: String
        let host: String
        let body: [String: Any]
        let traceId: String
        let parentId: String?
        let spanId = TurnTracingRandom.hex(8)
        var lines: [String] = []
        var responseBody: Data?
        var output: String?
        var status: Int?
    }

    private final class Box: @unchecked Sendable {
        var calls: [String: Call] = [:]
    }

    private static let box = Mutex(Box())
    #if !os(WASI)
    private static let queue = DispatchQueue(label: "app.usebicycle.llm-generations", qos: .utility)
    #endif

    // URLRequest is FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    /// Analytics on, a model request with a JSON body, not to Bicycle.
    public static func wants(_ request: URLRequest) -> Bool {
        guard let url = request.url, !BicycleAuthorization.isBicycle(url), request.httpBody != nil else { return false }
        return TurnTracing.analyticsOn
    }
    #endif

    #if !os(WASI)
    public static func begin(id: String, component: String, request: URLRequest) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let context = TurnTracing.active
            ?? TurnTracing.current.map { TurnTracing.Context(traceId: TurnTracing.traceId($0),
                                                           spanId: TurnTracing.rootSpanId($0)) }
        let call = Call(started: Date(), component: component, host: request.url?.host ?? "",
                        body: body, traceId: context?.traceId ?? TurnTracingRandom.hex(16),
                        parentId: context?.spanId)
        box.withLock { $0.calls[id] = call }
    }
    #endif

    public static func response(_ id: String, status: Int?, body: Data) {
        guard !id.isEmpty else { return }
        box.withLock { box in
            guard box.calls[id] != nil else { return }
            box.calls[id]?.responseBody = body
            if let status { box.calls[id]?.status = status }
        }
    }

    public static func status(_ id: String, _ status: Int) {
        guard !id.isEmpty else { return }
        box.withLock { $0.calls[id]?.status = status }
    }

    public static func line(_ id: String, _ line: String) {
        guard !id.isEmpty else { return }
        box.withLock { box in
            guard box.calls[id] != nil else { return }
            box.calls[id]?.lines.append(line)
        }
    }

    public static func output(_ id: String, _ text: String) {
        guard !id.isEmpty else { return }
        box.withLock { $0.calls[id]?.output = text }
    }

    public static func finish(_ id: String, error: String?) {
        guard !id.isEmpty, let call = box.withLock({ $0.calls.removeValue(forKey: id) }) else { return }
        let ended = Date()
        #if os(WASI)
        Task.detached(priority: .utility) { capture(call, ended: ended, error: error) }
        #else
        queue.async { capture(call, ended: ended, error: error) }
        #endif
    }

    // MARK: - Building the event

    private static func capture(_ call: Call, ended: Date, error: String?) {
        var usage = Usage()
        var streamed = ""
        var servedModel: String?
        var objects: [[String: Any]] = []
        if let data = call.responseBody, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            objects.append(object)
        }
        for line in call.lines {
            var payload = line.hasPrefix("data:") ? String(line.dropFirst(5)) : line
            payload = payload.trimmingCharacters(in: .whitespaces)
            guard payload.hasPrefix("{"), let data = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            objects.append(object)
        }
        for object in objects {
            usage.read(object)
            streamed += deltaText(object)
            if servedModel == nil {
                servedModel = object["model"] as? String
                    ?? (object["message"] as? [String: Any])?["model"] as? String
                    ?? (object["response"] as? [String: Any])?["model"] as? String
            }
        }
        if streamed.isEmpty, let object = objects.first { streamed = wholeText(object) }
        let output = call.output ?? streamed
        let failed = error != nil || (call.status.map { !(200..<300).contains($0) } ?? false)

        var properties: [String: ProductEventValue] = [
            "$ai_trace_id": .string(call.traceId),
            "$ai_span_id": .string(call.spanId),
            "$ai_model": .string(servedModel ?? call.body["model"] as? String ?? "unknown"),
            "$ai_provider": .string(provider(host: call.host, component: call.component)),
            "$ai_latency": .double(ended.timeIntervalSince(call.started)),
            "$ai_is_error": .bool(failed),
            "$ai_span_name": .string(call.component),
            "$ai_stream": .bool(!call.lines.isEmpty),
        ]
        if let parent = call.parentId { properties["$ai_parent_id"] = .string(parent) }
        if let value = usage.input { properties["$ai_input_tokens"] = .int(value) }
        if let value = usage.output { properties["$ai_output_tokens"] = .int(value) }
        if let value = usage.cached { properties["$ai_cache_read_input_tokens"] = .int(value) }
        if let status = call.status { properties["$ai_http_status"] = .int(status) }
        if failed { properties["$ai_error"] = .string(String((error ?? "HTTP \(call.status ?? 0)").prefix(500))) }
        if TurnTracing.sharesText {
            if let input = inputJSON(call.body) { properties["$ai_input"] = .json(input) }
            if let choices = try? JSONSerialization.data(withJSONObject: [["role": "assistant", "content": output]]) {
                properties["$ai_output_choices"] = .json(String(decoding: choices, as: UTF8.self))
            }
        }
        ProductEvents.capture("$ai_generation", properties)
    }

    /// `system` first when the dialect keeps it apart (Anthropic, Responses `instructions`).
    static func inputJSON(_ body: [String: Any]) -> String? {
        var messages: [Any] = []
        if let system = body["system"] { messages.append(["role": "system", "content": system]) }
        if let instructions = body["instructions"] as? String { messages.append(["role": "system", "content": instructions]) }
        if let list = body["messages"] as? [Any] { messages += list }
        else if let list = body["input"] as? [Any] { messages += list }
        else if let text = body["input"] as? String { messages.append(["role": "user", "content": text]) }
        else if let state = body["state"], let questions = body["questions"] {
            // A System One call on the person's own endpoint.
            messages.append(["role": "user", "content": ["state": state, "questions": questions]])
        }
        guard !messages.isEmpty, JSONSerialization.isValidJSONObject(messages),
              let data = try? JSONSerialization.data(withJSONObject: sanitized(messages)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Images and audio are described, never sent.
    static func sanitized(_ value: Any) -> Any {
        let cleaned = ModelTrace.sanitized(value)
        return JSONSerialization.isValidJSONObject([cleaned]) ? cleaned : String(describing: cleaned)
    }

    static func deltaText(_ object: [String: Any]) -> String {
        if let choices = object["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any], let text = delta["content"] as? String {
            return text
        }
        if let delta = object["delta"] as? [String: Any], let text = delta["text"] as? String { return text }
        if (object["type"] as? String) == "response.output_text.delta", let text = object["delta"] as? String {
            return text
        }
        return ""
    }

    static func wholeText(_ object: [String: Any]) -> String {
        if let choices = object["choices"] as? [[String: Any]],
           let message = choices.first?["message"] as? [String: Any], let text = message["content"] as? String {
            return text
        }
        if let content = object["content"] as? [[String: Any]] {
            return content.compactMap { $0["text"] as? String }.joined()
        }
        if let text = object["output_text"] as? String { return text }
        if let answers = object["answers"],
           let data = try? JSONSerialization.data(withJSONObject: answers) {
            return String(decoding: data, as: UTF8.self)
        }
        return ""
    }

    static func provider(host: String, component: String) -> String {
        let host = host.lowercased()
        if component == "voice.chatgpt" || host.hasSuffix("chatgpt.com") { return "chatgpt" }
        if host.hasSuffix("anthropic.com") { return "anthropic" }
        if host.hasSuffix("openai.com") { return "openai" }
        if host.hasSuffix("inceptionlabs.ai") { return "inception" }
        return "custom"
    }

    private struct Usage {
        var input: Int?
        var output: Int?
        var cached: Int?

        mutating func read(_ object: [String: Any]) {
            let usages = [object["usage"], (object["message"] as? [String: Any])?["usage"],
                          (object["response"] as? [String: Any])?["usage"]].compactMap { $0 as? [String: Any] }
            for usage in usages {
                if let value = usage["prompt_tokens"] as? Int ?? usage["input_tokens"] as? Int { input = value }
                if let value = usage["completion_tokens"] as? Int ?? usage["output_tokens"] as? Int { output = value }
                if let value = usage["cache_read_input_tokens"] as? Int
                    ?? (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int
                    ?? (usage["input_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int {
                    cached = value
                }
            }
        }
    }
}
