import Foundation
import Network
import Runtime

/// Each request needs a bearer token scoped to one board, so an agent sees only its own board's tabs.
public final class BrowserMCPServer: @unchecked Sendable {
    public enum StartError: Error {
        case failed(String)
        case timedOut
    }

    /// Returns nil for a notification (answered 202 with no body).
    public typealias Handler = @Sendable (Data, String) async -> Data?

    private let handler: Handler
    private let log: @Sendable (String) -> Void
    private let queue = DispatchQueue(label: "BrowserMCPServer")
    private let lock = NSLock()
    private var listener: NWListener?
    private var boundPort: Int?
    private var scopes: [String: String] = [:]

    public init(handler: @escaping Handler, log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.handler = handler
        self.log = log
    }

    public var url: URL? {
        lock.withLock { boundPort }.flatMap { URL(string: "http://127.0.0.1:\($0)/mcp") }
    }

    public var isRunning: Bool { lock.withLock { listener != nil && boundPort != nil } }

    // MARK: - Tokens

    /// Pass `token` to choose it (the probe does, for a repeatable command line).
    @discardableResult
    public func issueToken(scope: String, token: String? = nil) -> String {
        let value = token ?? Self.randomToken()
        lock.withLock { scopes[value] = scope }
        return value
    }

    public func revoke(_ token: String) {
        _ = lock.withLock { scopes.removeValue(forKey: token) }
    }

    func scope(forToken token: String) -> String? { lock.withLock { scopes[token] } }

    static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 24)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Listening

    public func start(port: Int? = nil) throws {
        if isRunning { return }
        let parameters = NWParameters.tcp
        let requested = port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) } ?? .any
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: requested)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        let settled = DispatchSemaphore(value: 0)
        let failure = Box<String?>(nil)
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            switch state {
            case .ready:
                if let self, let port = listener?.port?.rawValue {
                    self.lock.withLock { self.boundPort = Int(port) }
                }
                settled.signal()
            case let .failed(error):
                failure.value = String(describing: error)
                settled.signal()
            case .cancelled:
                settled.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        lock.withLock { self.listener = listener }
        listener.start(queue: queue)
        let outcome = settled.wait(timeout: .now() + 5)
        guard outcome == .success, isRunning else {
            stop()
            if outcome == .timedOut { throw StartError.timedOut }
            throw StartError.failed(failure.value ?? "listener cancelled")
        }
    }

    public func stop() {
        let listener: NWListener? = lock.withLock {
            let taken = self.listener
            self.listener = nil
            boundPort = nil
            return taken
        }
        listener?.newConnectionHandler = nil
        listener?.cancel()
    }

    // MARK: - One request

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffered: Data())
    }

    private func receive(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffered = buffered
            if let data { buffered.append(data) }
            switch LoopbackHTTP.parse(buffered) {
            case let .complete(request, _):
                self.respond(to: request, on: connection)
            case .incomplete where !(isComplete || error != nil):
                self.receive(on: connection, buffered: buffered)
            case .incomplete:
                connection.cancel()
            case let .invalid(status):
                self.send(LoopbackHTTP.response(status: status), on: connection)
            }
        }
    }

    private func respond(to request: LoopbackHTTP.Request, on connection: NWConnection) {
        guard request.path == "/mcp" || request.path == "/mcp/" else {
            send(LoopbackHTTP.response(status: 404), on: connection)
            return
        }
        let auth = request.headers["authorization"] ?? ""
        let token = auth.lowercased().hasPrefix("bearer ") ? String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces) : ""
        guard !token.isEmpty, let scope = scope(forToken: token) else {
            log("browser mcp \(request.method) 401")
            send(LoopbackHTTP.response(status: 401, extraHeaders: ["WWW-Authenticate: Bearer"],
                               body: Data(#"{"error":"a valid bearer token is required"}"#.utf8)), on: connection)
            return
        }
        switch request.method {
        case "POST":
            let handler = self.handler
            let body = request.body
            Task { [weak self] in
                let answer = await handler(body, scope)
                guard let self else { connection.cancel(); return }
                if let answer {
                    self.send(LoopbackHTTP.response(status: 200, contentType: "application/json", body: answer), on: connection)
                } else {
                    self.send(LoopbackHTTP.response(status: 202), on: connection)
                }
            }
        case "DELETE":
            send(LoopbackHTTP.response(status: 200), on: connection)
        default:
            // No server-sent event stream: every answer comes back on its POST.
            send(LoopbackHTTP.response(status: 405, extraHeaders: ["Allow: POST"]), on: connection)
        }
    }

    private func send(_ bytes: Data, on connection: NWConnection) {
        connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}

@MainActor
public final class BrowserMCPEndpoint {
    public static let serverName = "bicycle_browser"
    static let protocolVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private let toolbox: BrowserToolbox

    public init(toolbox: BrowserToolbox) {
        self.toolbox = toolbox
    }

    public nonisolated func handler() -> BrowserMCPServer.Handler {
        { [weak self] body, scope in
            await self?.handle(body, scope: scope)
        }
    }

    public func handle(_ body: Data, scope: String) async -> Data? {
        guard let object = try? JSONSerialization.jsonObject(with: body) else {
            return Self.encode(["jsonrpc": "2.0", "id": NSNull(),
                                "error": ["code": -32700, "message": "Parse error"]])
        }
        if let batch = object as? [[String: Any]] {
            var answers: [Any] = []
            for message in batch {
                if let answer = await answer(message, scope: scope) { answers.append(answer) }
            }
            return answers.isEmpty ? nil : Self.encode(answers)
        }
        guard let message = object as? [String: Any] else {
            return Self.encode(["jsonrpc": "2.0", "id": NSNull(),
                                "error": ["code": -32600, "message": "Invalid Request"]])
        }
        return await answer(message, scope: scope).map(Self.encode)
    }

    private func answer(_ message: [String: Any], scope: String) async -> [String: Any]? {
        let method = message["method"] as? String ?? ""
        guard let id = message["id"] else { return nil }
        let params = message["params"] as? [String: Any] ?? [:]
        func result(_ value: Any) -> [String: Any] { ["jsonrpc": "2.0", "id": id, "result": value] }
        switch method {
        case "initialize":
            let asked = params["protocolVersion"] as? String ?? ""
            let version = Self.protocolVersions.contains(asked) ? asked : Self.protocolVersions[0]
            return result([
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": Self.serverName, "version": "1.0"],
                "instructions": "Tools for the browser tabs on the person's Bicycle board, where they are signed in. "
                    + "Take browser_snapshot first and act by ref; every action returns a fresh snapshot and refs change after each one. "
                    + "Submitting a form asks the person first.",
            ])
        case "ping":
            return result([String: Any]())
        case "tools/list":
            return result(["tools": BrowserToolbox.definitions])
        case "tools/call":
            guard let name = params["name"] as? String else {
                return ["jsonrpc": "2.0", "id": id, "error": ["code": -32602, "message": "Missing tool name"]]
            }
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            let outcome = await toolbox.call(name, arguments: arguments, scope: scope)
            var content: [[String: Any]] = [["type": "text", "text": outcome.text]]
            if let png = outcome.imagePNG {
                content.append(["type": "image", "data": png.base64EncodedString(), "mimeType": "image/png"])
            }
            return result(["content": content, "isError": outcome.isError])
        default:
            return ["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]]
        }
    }

    static func encode(_ value: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
