import Foundation
import Network

/// `Cache-Control: no-store` so an edited file shows on reload; files resolving outside the root (symlinks too) get 403.
public final class StaticFileServer: ServedUnit, @unchecked Sendable {
    public enum StartError: Error, Equatable {
        case invalidPort(Int)
        case alreadyStarted
        case failed(String)
        case timedOut
    }

    static let maxRequestHead = 16 * 1024

    private let root: URL
    private let log: LogRing
    private let queue = DispatchQueue(label: "StaticFileServer")
    private let queueKey = DispatchSpecificKey<Void>()

    private let lock = NSLock()
    private var listener: NWListener?
    private var ready = false
    private var connections: [ObjectIdentifier: NWConnection] = [:]

    public init(root: URL, log: LogRing) {
        self.root = root
        self.log = log
        queue.setSpecific(key: queueKey, value: ())
    }

    public var isAlive: Bool { lock.withLock { listener != nil && ready } }

    public func start(port: Int) throws {
        guard (1...65_535).contains(port), let endpointPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw StartError.invalidPort(port)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: endpointPort)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        try lock.withLock {
            guard self.listener == nil else { throw StartError.alreadyStarted }
            self.listener = listener
        }

        let settled = DispatchSemaphore(value: 0)
        let failure = LockedBox<String?>(nil)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.setReady(true)
                settled.signal()
            case let .failed(error):
                failure.value = String(describing: error)
                self?.setReady(false)
                settled.signal()
            case .cancelled:
                self?.setReady(false)
                settled.signal()
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        listener.start(queue: queue)

        let outcome = settled.wait(timeout: .now() + 5)
        if outcome == .timedOut || !isAlive {
            stop()
            if outcome == .timedOut { throw StartError.timedOut }
            throw StartError.failed(failure.value ?? "listener cancelled")
        }
    }

    /// Waits briefly for the port to be released unless called on the server's own queue.
    public func stop() {
        let (listener, open): (NWListener?, [NWConnection]) = lock.withLock {
            let taken = (self.listener, Array(connections.values))
            self.listener = nil
            ready = false
            connections.removeAll()
            return taken
        }
        guard let listener else { return }
        open.forEach { $0.cancel() }
        let cancelled = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .cancelled = state { cancelled.signal() }
        }
        listener.newConnectionHandler = nil
        listener.cancel()
        if DispatchQueue.getSpecific(key: queueKey) == nil {
            _ = cancelled.wait(timeout: .now() + 2)
        }
    }

    private func setReady(_ value: Bool) {
        lock.withLock { ready = value }
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let accepted: Bool = lock.withLock {
            guard listener != nil else { return false }
            connections[id] = connection
            return true
        }
        guard accepted else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .cancelled, .failed:
                _ = self?.lock.withLock { self?.connections.removeValue(forKey: id) }
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffered: Data())
    }

    private func receive(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequestHead) {
            [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            var buffered = buffered
            if let data { buffered.append(data) }
            if let end = buffered.range(of: Data("\r\n\r\n".utf8)), end.lowerBound <= Self.maxRequestHead {
                self.respond(on: connection, head: buffered[buffered.startIndex..<end.lowerBound])
            } else if buffered.count > Self.maxRequestHead {
                self.send(Response(status: 400), method: "-", target: "-", on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffered: buffered)
            }
        }
    }

    private func respond(on connection: NWConnection, head: Data) {
        let requestLine = String(decoding: head, as: UTF8.self)
            .split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            send(Response(status: 400), method: "-", target: "-", on: connection)
            return
        }
        let method = String(parts[0])
        let target = String(parts[1])
        guard method == "GET" || method == "HEAD" else {
            send(Response(status: 405, extraHeaders: ["Allow: GET, HEAD"]), method: method, target: target, on: connection)
            return
        }
        send(response(for: target), method: method, target: target, on: connection)
    }

    // MARK: - Resolving a path

    func response(for target: String) -> Response {
        let rawPath = target.prefix { $0 != "?" && $0 != "#" }
        guard rawPath.hasPrefix("/"), let path = String(rawPath).removingPercentEncoding,
              !path.contains("\0") else {
            return Response(status: 400)
        }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        guard var file = contained(base.appendingPathComponent(path), in: base) else {
            return Response(status: 403)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) else {
            return Response(status: 404)
        }
        if isDirectory.boolValue {
            guard let index = contained(file.appendingPathComponent("index.html"), in: base) else {
                return Response(status: 403)
            }
            file = index
            guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return Response(status: 404)
            }
        }
        guard let body = try? Data(contentsOf: file) else { return Response(status: 404) }
        return Response(status: 200, contentType: Self.contentType(forExtension: file.pathExtension), body: body)
    }

    private func contained(_ candidate: URL, in base: URL) -> URL? {
        let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let basePath = base.path.hasSuffix("/") ? String(base.path.dropLast()) : base.path
        guard resolved.path == basePath || resolved.path.hasPrefix(basePath + "/") else { return nil }
        return resolved
    }

    static func contentType(forExtension ext: String) -> String {
        switch ext.lowercased() {
        case "html": "text/html; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "json": "application/json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "woff2": "font/woff2"
        case "ico": "image/x-icon"
        case "txt": "text/plain; charset=utf-8"
        default: "application/octet-stream"
        }
    }

    // MARK: - Writing a response

    struct Response {
        var status: Int
        var contentType = "text/plain; charset=utf-8"
        var body = Data()
        var extraHeaders: [String] = []

        init(status: Int, contentType: String? = nil, body: Data? = nil, extraHeaders: [String] = []) {
            self.status = status
            self.extraHeaders = extraHeaders
            if let contentType { self.contentType = contentType }
            self.body = body ?? Data("\(status) \(Self.reason(status))\n".utf8)
        }

        static func reason(_ status: Int) -> String {
            switch status {
            case 200: "OK"
            case 400: "Bad Request"
            case 403: "Forbidden"
            case 404: "Not Found"
            case 405: "Method Not Allowed"
            default: "Error"
            }
        }

        func bytes(includingBody: Bool) -> Data {
            var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\n"
            head += "Content-Type: \(contentType)\r\n"
            head += "Content-Length: \(body.count)\r\n"
            head += "Cache-Control: no-store\r\n"
            head += "Connection: close\r\n"
            for header in extraHeaders { head += header + "\r\n" }
            head += "\r\n"
            var data = Data(head.utf8)
            if includingBody { data.append(body) }
            return data
        }
    }

    private func send(_ response: Response, method: String, target: String, on connection: NWConnection) {
        log.append(Data("\(method) \(target) \(response.status)\n".utf8))
        connection.send(content: response.bytes(includingBody: method != "HEAD"),
                        contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
