import Base
import Foundation

/// Opt-in JSONL audit. CANVAS_MODEL_TRACE overrides CANVAS_TRACE. Media is described, never retained.
public enum ModelTrace {
    @TaskLocal public static var flowID: String?

    public static let enabled: Bool = {
        let env = ProcessInfo.processInfo.environment
        let value = env["CANVAS_MODEL_TRACE"] ?? env["CANVAS_TRACE"] ?? "0"
        return ["1", "true", "yes"].contains(value.lowercased())
    }()

    private static let sink = Sink()

    @discardableResult
    public static func start(component: String, input: [String: Any]) -> String {
        guard enabled else { return "" }
        let id = UUID().uuidString
        event(id, stage: "request", data: ["component": component, "input": input])
        return id
    }

    public static func event(_ id: String, stage: String, data: [String: Any]) {
        if callLines, stage == "response.headers", let status = data["status"] as? Int {
            calls.status(id: id, status)
        }
        if stage == "response.headers", let status = data["status"] as? Int {
            LLMGenerations.status(id, status)
            TurnLedgerCalls.status(id, status)
        }
        if stage == "output", let text = data["text"] as? String { LLMGenerations.output(id, text) }
        guard enabled else { return }
        sink.write(id: id, flow: flowID, stage: stage, data: data)
    }

    // URLRequest is FoundationNetworking, which WASI lacks.
    #if !os(WASI)
    public static func request(component: String, request: URLRequest) -> String {
        let generation = LLMGenerations.wants(request)
        let ledger = TurnLedgerCalls.target(component: component)
        guard enabled || callLines || generation || ledger != nil else { return "" }
        guard enabled else {
            let id = UUID().uuidString
            if callLines { calls.begin(id: id, component: component, request: request) }
            if generation { LLMGenerations.begin(id: id, component: component, request: request) }
            if let ledger { TurnLedgerCalls.begin(id: id, target: ledger, component: component, request: request) }
            return id
        }
        var input: [String: Any] = ["method": request.httpMethod ?? "GET"]
        if let url = request.url { input["endpoint"] = endpoint(url) }
        if let body = request.httpBody {
            input["body_bytes"] = body.count
            input["body"] = (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]))
                ?? String(decoding: body, as: UTF8.self)
        } else if request.httpBodyStream != nil {
            input["body"] = ["omitted": "streaming request body"]
        }
        // Headers are excluded: authorization, cookies and signed vendor headers must never enter a trace.
        let id = start(component: component, input: input)
        if callLines { calls.begin(id: id, component: component, request: request) }
        if generation { LLMGenerations.begin(id: id, component: component, request: request) }
        if let ledger { TurnLedgerCalls.begin(id: id, target: ledger, component: component, request: request) }
        return id
    }
    #endif

    /// The one place that converts for readers that take `URLRequest`. On WASI nothing is traced yet.
    public static func request(component: String, request: HTTPRequest) -> String {
        #if os(WASI)
        return ""
        #else
        return Self.request(component: component, request: request.urlRequest)
        #endif
    }

    public static func response(_ id: String, status: Int?, body: Data) {
        LLMGenerations.response(id, status: status, body: body)
        TurnLedgerCalls.response(id, status: status, body: body)
        if callLines {
            if let status { calls.status(id: id, status) }
            calls.served(id: id, from: body)
        }
        guard enabled else { return }
        var data: [String: Any] = ["body_bytes": body.count,
            "body": (try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]))
                ?? String(decoding: body, as: UTF8.self)]
        if let status { data["status"] = status }
        event(id, stage: "response", data: data)
    }

    public static func line(_ id: String, _ line: String) {
        LLMGenerations.line(id, line)
        TurnLedgerCalls.line(id, line)
        if callLines, line.contains("\"model\"") {
            let payload = line.hasPrefix("data:") ? String(line.dropFirst(5)) : line
            calls.served(id: id, from: Data(payload.utf8))
        }
        guard enabled else { return }
        let payload = line.hasPrefix("data:") ? String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces) : line
        if let bytes = payload.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: bytes, options: [.fragmentsAllowed]) {
            event(id, stage: "response.line", data: ["payload": object])
        } else {
            event(id, stage: "response.line", data: ["text": line])
        }
    }

    public static func finish(_ id: String, error: String? = nil) {
        LLMGenerations.finish(id, error: error)
        TurnLedgerCalls.finish(id, error: error)
        if callLines { calls.end(id: id, error: error) }
        guard enabled else { return }
        event(id, stage: "complete", data: error.map { ["error": $0] } ?? ["status": "ok"])
    }

    public static func endpoint(_ url: URL) -> String {
        guard var value = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        value.user = nil; value.password = nil; value.query = nil; value.fragment = nil
        return value.string ?? ""
    }

    /// Full text survives except credentials and embedded media.
    public static func sanitized(_ value: Any, key: String = "") -> Any {
        let lowered = key.lowercased().replacingOccurrences(of: "-", with: "_")
        let secretKeys: Set<String> = ["authorization", "proxy_authorization", "cookie", "set_cookie",
            "api_key", "apikey", "access_token", "refresh_token", "id_token", "client_secret", "password", "secret", "token"]
        if secretKeys.contains(lowered) || lowered.hasSuffix("_api_key") { return "[REDACTED]" }
        if let data = value as? Data { return ["omitted": "binary", "bytes": data.count] }
        if let url = value as? URL { return endpoint(url) }
        if let object = value as? [String: Any] {
            let type = (object["type"] as? String ?? "").lowercased()
            let media = type.contains("audio") || type.contains("image") || type == "base64" || lowered.contains("audio") || lowered.contains("image")
            return object.mapValues { $0 }.reduce(into: [String: Any]()) { result, pair in
                let k = pair.key.lowercased()
                if (media && ["data", "audio", "b64_json", "samples", "bytes", "delta", "result"].contains(k)) || ["b64_json", "pcm", "samples"].contains(k) {
                    result[pair.key] = ["omitted": "media", "encoded_characters": (pair.value as? String)?.count ?? 0]
                } else {
                    result[pair.key] = sanitized(pair.value, key: pair.key)
                }
            }
        }
        if let list = value as? [Any] { return list.map { sanitized($0, key: key) } }
        if let string = value as? String {
            var text = string
            if let bytes = string.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: bytes),
               let redacted = try? JSONSerialization.data(withJSONObject: sanitized(object), options: [.sortedKeys]),
               let encoded = String(data: redacted, encoding: .utf8) {
                return encoded
            }
            // Inline data URIs are media payloads even when nested in text.
            for pattern in ["data:(?:image|audio|video)/[^\\s\\\"']+", "(?i)Bearer\\s+[A-Za-z0-9._~+/=-]+", "\\b(?:sk|sk-proj|sk-ant)-[A-Za-z0-9_-]{12,}"] {
                if let regex = try? NSRegularExpression(pattern: pattern) {
                    text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[REDACTED]")
                }
            }
            if let assignment = try? NSRegularExpression(pattern: #"(?i)((?:[A-Z0-9_]*(?:API_KEY|ACCESS_TOKEN|REFRESH_TOKEN|CLIENT_SECRET)|password|authorization|token|secret|apikey)\s*[=:]\s*)(?:"[^"]*"|'[^']*'|[^\s,;]+)"#) {
                text = assignment.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "$1[REDACTED]")
            }
            if ["url", "image_url", "audio_url", "endpoint", "artifactreference"].contains(lowered), let url = URL(string: text), url.scheme != nil {
                text = endpoint(url)
            }
            return text
        }
        if let number = value as? NSNumber { return number.doubleValue.isFinite ? value : String(describing: value) }
        if value is NSNull { return value }
        return String(describing: value)
    }

    private final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private let session = UUID().uuidString
        private var handle: FileHandle?
        private var failed = false
        private var sequence = 0

        func write(id: String, flow: String?, stage: String, data: [String: Any]) {
            lock.lock(); defer { lock.unlock() }
            guard !failed else { return }
            do {
                if handle == nil {
                    let env = ProcessInfo.processInfo.environment
                    let directory = env["CANVAS_MODEL_TRACE_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
                        ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".canvas-mac/model-traces", isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                    let path = directory.appendingPathComponent("\(session).jsonl")
                    guard FileManager.default.createFile(atPath: path.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    handle = try FileHandle(forWritingTo: path)
                    FileHandle.standardError.write(Data("[canvas model trace] \(path.path)\n".utf8))
                }
                sequence += 1
                var record: [String: Any] = ["schema_version": 1, "session_id": session,
                    "call_id": id, "sequence": sequence, "timestamp": Date().timeIntervalSince1970,
                    "stage": stage, "data": ModelTrace.sanitized(data)]
                if let flow { record["flow_id"] = flow }
                var bytes = try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys, .fragmentsAllowed])
                bytes.append(0x0a)
                try handle?.write(contentsOf: bytes)
            } catch {
                failed = true
                FileHandle.standardError.write(Data("[canvas model trace] logging disabled after file write failure\n".utf8))
            }
        }
    }
}
