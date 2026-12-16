import Base
import Foundation
import Synchronization

/// The turn is `TurnLedger.scope`'s, else the active span's, else the latest. The hot path only appends counts under a lock.
public enum TurnLedgerCalls {
    struct Target {
        let op: UUID
        let part: String
        let purpose: String
        let background: Bool
        let synthetic: Bool
        var held = false
    }

    private struct Call: @unchecked Sendable {
        let op: UUID
        let name: String
        let purpose: String
        let started: Date
        let body: Data?
        let contextChars: Int?
        let component: String
        let held: Bool
        var firstAt: Date?
        var output = 0
        var served: String?
        var status: Int?
        var thinking = ""
        var thinkingShown: Date?
    }

    private static let calls = Mutex<[String: Call]>([:])

    static let ownTurn: Set<String> = [
        "paste_plan", "brief", "deep_read", "author", "example_writer", "whiteboard", "follow_ups",
    ]

    static func target(component: String) -> Target? {
        let purpose = ModelTrace.purpose ?? (component.hasPrefix("jev.")
            ? "jev_" + component.dropFirst(4) : ModelTrace.purpose(forComponent: component))
        let named = (TurnLedger.scope?.part ?? purpose)
            .replacingOccurrences(of: ".", with: "_").replacingOccurrences(of: " ", with: "_")
        if let scope = TurnLedger.scope {
            return Target(op: scope.op, part: named, purpose: purpose, background: scope.background, synthetic: false,
                          held: scope.held && scope.part != nil)
        }
        if let active = TurnTracing.active, let op = uuid(traceId: active.traceId) {
            return Target(op: op, part: named, purpose: purpose, background: false, synthetic: false)
        }
        if let current = TurnTracing.current {
            return Target(op: current, part: named, purpose: purpose, background: false, synthetic: false)
        }
        guard ownTurn.contains(named) else { return nil }
        return Target(op: UUID(), part: named, purpose: purpose, background: true, synthetic: true)
    }

    // URLRequest is FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    static func begin(id: String, target: Target, component: String, request: URLRequest) {
        guard !id.isEmpty else { return }
        var fields = ["purpose": target.purpose]
        if let chars = TurnLedger.contextChars { fields["context_chars"] = String(chars) }
        let name = TurnLedger.callStarted(op: target.op, part: target.part, background: target.background,
                                          synthetic: target.synthetic, held: target.held, fields: fields)
        let call = Call(op: target.op, name: name, purpose: target.purpose, started: Date(), body: request.httpBody,
                        contextChars: TurnLedger.contextChars, component: component, held: target.held)
        calls.withLock { $0[id] = call }
    }
    #endif

    static func status(_ id: String, _ status: Int) {
        guard !id.isEmpty else { return }
        calls.withLock { $0[id]?.status = status }
    }

    static func line(_ id: String, _ line: String) {
        guard !id.isEmpty, calls.withLock({ $0[id] != nil }) else { return }
        var payload = line.hasPrefix("data:") ? String(line.dropFirst(5)) : line
        payload = payload.trimmingCharacters(in: .whitespaces)
        guard payload.hasPrefix("{"), let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let text = LLMGenerations.deltaText(object).count + toolText(object)
        let reasoning = reasoningText(object)
        let model = servedModel(object)
        var first: (UUID, String)?
        var shown: (UUID, String, String)?
        calls.withLock { calls in
            guard var call = calls[id] else { return }
            if call.served == nil, let model { call.served = model }
            if text > 0 {
                call.output += text
                if call.firstAt == nil {
                    call.firstAt = Date()
                    first = (call.op, call.name)
                }
            }
            if let reasoning, !reasoning.isEmpty {
                call.thinking = String((call.thinking + reasoning).suffix(400))
                let now = Date()
                if call.thinkingShown.map({ now.timeIntervalSince($0) > 0.25 }) ?? true {
                    call.thinkingShown = now
                    shown = (call.op, call.name, call.thinking)
                }
            }
            calls[id] = call
        }
        if let first { TurnLedger.callFirstOutput(op: first.0, name: first.1) }
        if let shown { TurnLedger.thinking(shown.0, shown.1, shown.2) }
    }

    static func response(_ id: String, status: Int?, body: Data) {
        guard !id.isEmpty, calls.withLock({ $0[id] != nil }) else { return }
        let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let text = object.map { LLMGenerations.wholeText($0).count } ?? body.count
        let model = object.flatMap(servedModel)
        var first: (UUID, String)?
        calls.withLock { calls in
            guard var call = calls[id] else { return }
            if let status { call.status = status }
            if call.served == nil { call.served = model }
            if call.output == 0 { call.output = text }
            if call.firstAt == nil, text > 0 {
                call.firstAt = Date()
                first = (call.op, call.name)
            }
            calls[id] = call
        }
        if let first { TurnLedger.callFirstOutput(op: first.0, name: first.1) }
    }

    static func finish(_ id: String, error: String?) {
        guard !id.isEmpty, let call = calls.withLock({ $0.removeValue(forKey: id) }) else { return }
        let now = Date()
        let body = call.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        var fields: [String: String] = [
            "purpose": call.purpose,
            "model": body["model"] as? String ?? "-",
            "served": call.served ?? "-",
            "effort": ModelTrace.effort(in: body) ?? "-",
            "stream": (body["stream"] as? Bool ?? (call.component == "voice.chatgpt")) ? "yes" : "no",
            "ttft_ms": call.firstAt.map { String(Int($0.timeIntervalSince(call.started) * 1000)) } ?? "-",
            "total_ms": String(Int(now.timeIntervalSince(call.started) * 1000)),
            "prompt_chars": String(promptChars(body)),
            "output_chars": String(call.output),
        ]
        if let chars = call.contextChars { fields["context_chars"] = String(chars) }
        if let status = call.status { fields["status"] = String(status) }
        let failedStatus = call.status.map { !(200..<300).contains($0) } ?? false
        let state: TurnLedger.State
        var reason: String?
        if let error, error.lowercased().contains("cancel") {
            state = .cancelled
            reason = "cancelled"
        } else if let error {
            state = .failed
            reason = error
        } else if failedStatus {
            state = .failed
            reason = "http_\(call.status ?? 0)"
        } else {
            state = .done
        }
        TurnLedger.callEnded(op: call.op, name: call.name, state: state, reason: reason, fields: fields,
                             held: call.held)
    }

    // MARK: Reading the wire

    /// Less media.
    static func promptChars(_ body: [String: Any]) -> Int {
        ["system", "instructions", "messages", "input", "state", "questions"].reduce(0) {
            $0 + strings(body[$1])
        }
    }

    private static func strings(_ value: Any?) -> Int {
        switch value {
        case let text as String: return text.count
        case let list as [Any]: return list.reduce(0) { $0 + strings($1) }
        case let object as [String: Any]:
            let media = (object["type"] as? String).map { $0.contains("image") || $0.contains("audio") } ?? false
            guard !media else { return 0 }
            return object.reduce(0) { total, pair in
                ["data", "image_url", "url", "source", "type", "role", "id", "name"].contains(pair.key)
                    ? total : total + strings(pair.value)
            }
        default: return 0
        }
    }

    private static func toolText(_ object: [String: Any]) -> Int {
        if let delta = object["delta"] as? [String: Any], let partial = delta["partial_json"] as? String {
            return partial.count
        }
        if let choices = object["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any],
           let tools = delta["tool_calls"] as? [[String: Any]] {
            return tools.reduce(0) { $0 + ((($1["function"] as? [String: Any])?["arguments"] as? String)?.count ?? 0) }
        }
        return 0
    }

    /// Anthropic `thinking_delta`, chat `reasoning_content`/`reasoning`, Responses reasoning deltas.
    static func reasoningText(_ object: [String: Any]) -> String? {
        if let delta = object["delta"] as? [String: Any], delta["type"] as? String == "thinking_delta" {
            return delta["thinking"] as? String
        }
        if let choices = object["choices"] as? [[String: Any]],
           let delta = choices.first?["delta"] as? [String: Any] {
            return delta["reasoning_content"] as? String ?? delta["reasoning"] as? String
        }
        if let type = object["type"] as? String, type.hasPrefix("response.reasoning"), type.hasSuffix(".delta") {
            return object["delta"] as? String
        }
        return nil
    }

    private static func servedModel(_ object: [String: Any]) -> String? {
        object["model"] as? String
            ?? (object["message"] as? [String: Any])?["model"] as? String
            ?? (object["response"] as? [String: Any])?["model"] as? String
    }

    static func uuid(traceId: String) -> UUID? {
        guard traceId.count == 32 else { return nil }
        let c = Array(traceId)
        let text = String(c[0..<8]) + "-" + String(c[8..<12]) + "-" + String(c[12..<16]) + "-"
            + String(c[16..<20]) + "-" + String(c[20..<32])
        return UUID(uuidString: text)
    }
}
