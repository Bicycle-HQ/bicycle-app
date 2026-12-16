import Base
import Foundation

/// Never logged: keys, headers, prompts, response text, URL paths or queries.
extension ModelTrace {
    public static let callLines: Bool = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"

    /// For when the send point cannot tell (a classifier shares the voice sender).
    @TaskLocal public static var purpose: String?
    @TaskLocal public static var route: String?
    @TaskLocal public static var fallbackFrom: String?

    public static func callLine(
        purpose: String, provider: String, model: String, effort: String?,
        host: String?, stream: Bool, route: String?, fallback: String? = nil
    ) -> String {
        var line = "[model] purpose=\(v(purpose)) provider=\(v(provider)) model=\(v(model))"
            + " effort=\(v(effort)) host=\(v(host)) stream=\(stream) route=\(v(route))"
        if let fallback { line += " fallback=\(v(fallback))" }
        return line
    }

    /// `status` is an HTTP status or a process exit code.
    public static func doneLine(
        purpose: String, model: String, status: String, ms: Int, served: String?
    ) -> String {
        var line = "[model] done purpose=\(v(purpose)) model=\(v(model)) status=\(v(status)) ms=\(ms)"
        if let served { line += " served=\(v(served))" }
        return line
    }

    /// For a choice with no request or completion, such as a recogniser or voice.
    public static func choice(purpose: String, provider: String, model: String, host: String? = nil, route: String? = nil) {
        guard callLines else { return }
        emit(callLine(purpose: purpose, provider: provider, model: model, effort: nil,
                      host: host, stream: true, route: route, fallback: fallbackFrom))
    }

    /// Returns a token for `cliEnded`.
    public static func cliStarted(binary: String, args: [String], label: String) -> String? {
        guard callLines else { return nil }
        let name = URL(fileURLWithPath: binary).lastPathComponent
        let provider = name == "codex" ? "codex-cli" : "claude-cli"
        var model = "default"
        var effort: String?
        for (index, arg) in args.enumerated() where index + 1 < args.count {
            let next = args[index + 1]
            switch arg {
            case "--model", "-m": model = next
            case "--effort": effort = next
            case "-c" where next.hasPrefix("model_reasoning_effort="):
                effort = String(next.dropFirst("model_reasoning_effort=".count))
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            default: break
            }
        }
        let purpose = ModelTrace.purpose ?? label
        let id = UUID().uuidString
        calls.register(id: id, purpose: purpose, model: model)
        emit(callLine(purpose: purpose, provider: provider, model: model, effort: effort,
                      host: nil, stream: args.contains("stream-json") || args.contains("--json"), route: route,
                      fallback: fallbackFrom))
        return id
    }

    public static func cliEnded(_ id: String?, status: String) {
        guard let id else { return }
        calls.end(id: id, error: nil, statusOverride: status)
    }

    // MARK: - Internals

    public static let calls = Calls()

    public static func emit(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Single tokens, so `key=value` stays greppable.
    private static func v(_ value: String?) -> String {
        guard let value, !value.isEmpty else { return "-" }
        return value.replacingOccurrences(of: " ", with: "_")
    }

    public static func purpose(forComponent component: String) -> String {
        if let purpose { return purpose }
        switch component {
        case "voice.http", "voice.chatgpt": return "voice"
        case "authoring.http": return "author"
        case "working-memory.http": return "memory"
        default:
            if component.hasPrefix("jev") { return "jev" }
            return component
        }
    }

    public static func provider(host: String?, component: String) -> String {
        let host = host?.lowercased() ?? ""
        if component == "voice.chatgpt" || host.hasSuffix("chatgpt.com") { return "chatgpt" }
        if host.hasSuffix("anthropic.com") { return "anthropic" }
        if host.hasSuffix("openai.com") { return "openai" }
        if host.hasSuffix("inceptionlabs.ai") { return "inception" }
        if host.contains("saral") || host == URL(string: BicycleGateway.baseURL)?.host?.lowercased() { return "saral" }
        return "custom"
    }

    public static func effort(in body: [String: Any]) -> String? {
        if let value = body["reasoning_effort"] as? String { return value }
        if let value = (body["reasoning"] as? [String: Any])?["effort"] as? String { return value }
        if let value = (body["output_config"] as? [String: Any])?["effort"] as? String { return value }
        if let thinking = body["thinking"] as? [String: Any] {
            if let budget = thinking["budget_tokens"] { return "thinking:\(budget)" }
            if let type = thinking["type"] as? String { return "thinking:\(type)" }
        }
        return nil
    }

    public final class Calls: @unchecked Sendable {
        private struct Call { let purpose: String; let model: String; let start: UInt64; var status: Int?; var served: String? }
        private let lock = NSLock()
        private var open: [String: Call] = [:]

        // URLRequest is FoundationNetworking, which WASI lacks.
        #if !os(WASI)
        func begin(id: String, component: String, request: URLRequest) {
            let body = request.httpBody.flatMap {
                try? JSONSerialization.jsonObject(with: $0) as? [String: Any]
            } ?? [:]
            let host = request.url?.host
            let purpose = ModelTrace.purpose(forComponent: component)
            let model = body["model"] as? String ?? "-"
            register(id: id, purpose: purpose, model: model)
            ModelTrace.emit(ModelTrace.callLine(
                purpose: purpose, provider: ModelTrace.provider(host: host, component: component),
                model: model, effort: ModelTrace.effort(in: body), host: host,
                stream: body["stream"] as? Bool ?? (component == "voice.chatgpt"),
                route: ModelTrace.route, fallback: ModelTrace.fallbackFrom))
        }
        #endif

        func register(id: String, purpose: String, model: String) {
            lock.lock(); defer { lock.unlock() }
            open[id] = Call(purpose: purpose, model: model, start: uptimeNanoseconds())
        }

        func status(id: String, _ status: Int) {
            lock.lock(); defer { lock.unlock() }
            open[id]?.status = status
        }

        func served(id: String, from data: Data) {
            lock.lock()
            let wanted = open[id] != nil && open[id]?.served == nil
            lock.unlock()
            guard wanted,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            let model = object["model"] as? String
                ?? (object["message"] as? [String: Any])?["model"] as? String
                ?? (object["response"] as? [String: Any])?["model"] as? String
            guard let model else { return }
            lock.lock(); defer { lock.unlock() }
            if open[id]?.served == nil { open[id]?.served = model }
        }

        func end(id: String, error: String?, statusOverride: String? = nil) {
            lock.lock()
            let call = open.removeValue(forKey: id)
            lock.unlock()
            guard let call else { return }
            let ms = Int((uptimeNanoseconds() - call.start) / 1_000_000)
            let status = statusOverride ?? call.status.map(String.init) ?? (error == nil ? "ok" : "error")
            ModelTrace.emit(ModelTrace.doneLine(purpose: call.purpose, model: call.model,
                                                status: status, ms: ms, served: call.served))
        }
    }
}
