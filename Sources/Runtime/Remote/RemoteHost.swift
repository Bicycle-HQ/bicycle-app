import Base
import Foundation
import Network

/// The loopback server the web drives through `tailscale serve`: one environment route and one board stream.
public final class RemoteHost: @unchecked Sendable {
    public typealias Events = @Sendable (CoreEvent) async -> Void
    public typealias Commands = @Sendable () async -> AsyncStream<CoreCommand>

    static let allowedOrigins: Set<String> = {
        var origins: Set<String> = ["https://app.usebicycle.app"]
        #if DEBUG
        origins.insert("http://localhost:5173")
        #endif
        return origins
    }()

    /// Stored once, so the web can tell this Mac from others.
    public static var environmentID: String {
        let key = "remoteHost.environmentId"
        if let stored = UserDefaults.standard.string(forKey: key) { return stored }
        let made = UUID().uuidString
        UserDefaults.standard.set(made, forKey: key)
        return made
    }

    /// New each launch, so a probe can tell this run's host from a stale serve of an earlier one.
    public static let runID = UUID().uuidString

    private let events: Events
    private let commands: Commands
    private let auth: RemoteAuth
    private let queue = DispatchQueue(label: "RemoteHost")
    private var listener: NWListener?
    private var sockets: [ObjectIdentifier: RemoteSocket] = [:]

    public init(auth: RemoteAuth, events: @escaping Events, commands: @escaping Commands) {
        self.auth = auth
        self.events = events
        self.commands = commands
    }

    /// The bound loopback port.
    public func start() async throws -> Int {
        guard let free = LoopbackPort.free(), let port = NWEndpoint.Port(rawValue: UInt16(free)) else {
            throw NWError.posix(.EADDRNOTAVAIL)
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        try await withCheckedThrowingContinuation { (settled: CheckedContinuation<Void, Error>) in
            let once = OnceFlag()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { settled.resume() }
                case let .failed(error): if once.take() { settled.resume(throwing: error) }
                case .cancelled: if once.take() { settled.resume(throwing: CancellationError()) }
                default: break
                }
            }
            queue.sync { self.listener = listener }
            listener.start(queue: queue)
        }
        Trace.line("remote: host listening port=\(free)")
        return free
    }

    public func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
            for socket in sockets.values { socket.close(1001, "host stopped") }
            sockets = [:]
        }
        Trace.line("remote: host stopped")
    }

    // MARK: - HTTP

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
            case let .complete(request, consumed):
                self.respond(to: request, leftover: Data(buffered.dropFirst(consumed)), on: connection)
            case .incomplete where !(isComplete || error != nil):
                self.receive(on: connection, buffered: buffered)
            case .incomplete:
                connection.cancel()
            case let .invalid(status):
                Self.reply(LoopbackHTTP.response(status: status), on: connection)
            }
        }
    }

    private func respond(to request: LoopbackHTTP.Request, leftover: Data, on connection: NWConnection) {
        let origin = request.headers["origin"] ?? ""
        guard Self.allowedOrigins.contains(origin) else {
            Trace.line("remote: refused origin=\(origin.isEmpty ? "none" : origin) \(request.method) \(request.path)")
            Self.reply(LoopbackHTTP.response(status: 403), on: connection)
            return
        }
        let cors = ["Access-Control-Allow-Origin: \(origin)", "Vary: Origin"]
        switch (request.method, request.path) {
        case ("OPTIONS", _):
            Self.reply(LoopbackHTTP.response(status: 204, extraHeaders: cors + [
                "Access-Control-Allow-Methods: GET, OPTIONS",
                "Access-Control-Allow-Headers: content-type",
                "Access-Control-Max-Age: 600",
            ]), on: connection)
        case ("GET", "/.well-known/bicycle/environment"):
            let body = (try? JSONSerialization.data(withJSONObject: [
                "environmentId": Self.environmentID,
                "runId": Self.runID,
                "deviceName": Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
                "appVersion": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            ], options: [.sortedKeys])) ?? Data()
            Self.reply(LoopbackHTTP.response(status: 200, contentType: "application/json", extraHeaders: cors, body: body),
                       on: connection)
        case ("GET", "/v1/stream"):
            upgrade(request, origin: origin, leftover: leftover, on: connection)
        default:
            Self.reply(LoopbackHTTP.response(status: 404, extraHeaders: cors), on: connection)
        }
    }

    private func upgrade(_ request: LoopbackHTTP.Request, origin: String, leftover: Data, on connection: NWConnection) {
        var throughServe = !(request.headers["tailscale-user-login"] ?? "").isEmpty
        #if DEBUG
        if origin.hasPrefix("http://localhost") { throughServe = true }
        #endif
        guard throughServe, request.headers["upgrade"]?.lowercased() == "websocket",
              let key = request.headers["sec-websocket-key"] else {
            Trace.line("remote: refused stream (serve=\(throughServe))")
            Self.reply(LoopbackHTTP.response(status: throughServe ? 400 : 403), on: connection)
            return
        }
        let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + "Sec-WebSocket-Accept: \(RemoteFrames.acceptKey(key))\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
        let socket = RemoteSocket(connection: connection, queue: queue, auth: auth, events: events, commands: commands)
        let id = ObjectIdentifier(socket)
        sockets[id] = socket
        socket.onClosed = { [weak self] in self?.sockets[id] = nil }
        socket.open(leftover: leftover)
    }

    private static func reply(_ bytes: Data, on connection: NWConnection) {
        connection.send(content: bytes, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// One board stream. Everything runs on the host's queue.
final class RemoteSocket: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let auth: RemoteAuth
    private let events: RemoteHost.Events
    private let commands: RemoteHost.Commands
    private var buffer = Data()
    private var fragments = Data()
    private var authed = false
    private var closed = false
    private var deadline: DispatchWorkItem?
    private var pump: Task<Void, Never>?
    private var inbound: AsyncStream<CoreEvent>.Continuation?
    /// The client's own id from its auth frame; `boardSync` names it as the holder.
    private var deviceID = ""
    private var held: Set<UUID> = []
    /// The board this socket last opened; its input counts only while this socket holds it.
    private var open: UUID?
    var onClosed: (() -> Void)?

    init(connection: NWConnection, queue: DispatchQueue, auth: RemoteAuth,
         events: @escaping RemoteHost.Events, commands: @escaping RemoteHost.Commands) {
        self.connection = connection
        self.queue = queue
        self.auth = auth
        self.events = events
        self.commands = commands
    }

    func open(leftover: Data) {
        Trace.line("remote: socket open")
        closeAt(Date().addingTimeInterval(5), reason: "no auth")
        buffer = leftover
        drain()
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self, !self.closed else { return }
            if let data { self.buffer.append(data) }
            self.drain()
            if isComplete || error != nil { self.close(1006, "gone") } else if !self.closed { self.receive() }
        }
    }

    private func drain() {
        while !closed {
            switch RemoteFrames.read(buffer) {
            case .incomplete: return
            case .invalid: close(1002, "bad frame"); return
            case let .frame(frame, consumed):
                buffer = Data(buffer.dropFirst(consumed))
                handle(frame)
            }
        }
    }

    private func handle(_ frame: RemoteFrames.Frame) {
        switch RemoteFrames.Opcode(rawValue: frame.opcode) {
        case .ping: write(RemoteFrames.encode(.pong, frame.payload))
        case .pong: break
        case .close: close(1000, "")
        case .text, .continuation:
            guard fragments.count + frame.payload.count <= LoopbackHTTP.maxBody else { return close(1009, "too big") }
            fragments.append(frame.payload)
            guard frame.fin else { return }
            let message = fragments
            fragments = Data()
            let isAuth = ((try? JSONSerialization.jsonObject(with: message)) as? [String: Any])?["type"] as? String == "auth"
            authed && !isAuth ? forward(message) : authenticate(message)
        default: close(1003, "text only")
        }
    }

    private func authenticate(_ message: Data) {
        let object = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any]
        guard object?["type"] as? String == "auth", let token = object?["token"] as? String,
              let device = object?["deviceId"] as? String, !device.isEmpty, !authed || device == deviceID else {
            close(4401, "auth first")
            return
        }
        deviceID = device
        let auth = auth
        Task { [weak self] in
            let verdict = await auth.verify(token)
            self?.queue.async { self?.authenticated(verdict) }
        }
    }

    private func authenticated(_ verdict: Result<Date, RemoteAuth.Refusal>) {
        guard !closed else { return }
        guard case let .success(exp) = verdict else {
            if case let .failure(refusal) = verdict { Trace.line("remote: auth refused \(refusal)") }
            close(4401, "unauthorized")
            return
        }
        closeAt(exp, reason: "token expired")
        // A fresh token on a live socket only moves the deadline.
        guard !authed else { return Trace.line("remote: auth renewed") }
        authed = true
        Trace.line("remote: auth ok")
        let (stream, continuation) = AsyncStream<CoreEvent>.makeStream()
        inbound = continuation
        let events = events, commands = commands
        pump = Task { [weak self] in
            let out = await commands()
            let reader = Task { [weak self] in
                let encoder = CoreProtocol.makeEncoder()
                for await command in out where RemoteFrames.outbound.contains(command.type) {
                    // The engine owns the holder: its latest boardSync says whether this socket holds the board.
                    if case let .boardSync(boardID, _, holder) = command {
                        self?.queue.async { if let self { if holder == self.deviceID { self.held.insert(boardID) } else { self.held.remove(boardID) } } }
                    }
                    Self.traceOut(command)
                    guard let data = try? encoder.encode(command) else { continue }
                    self?.queue.async { self?.write(RemoteFrames.encode(.text, data)) }
                }
            }
            await events(.listBoards)
            for await event in stream { await events(event) }
            reader.cancel()
        }
    }

    private func forward(_ message: Data) {
        guard let event = try? CoreProtocol.makeDecoder().decode(CoreEvent.self, from: message),
              RemoteFrames.inbound.contains(event.type) else {
            Trace.line("remote: dropped inbound frame (\(message.count) bytes)")
            return
        }
        if let open, !held.contains(open), !RemoteFrames.navigation.contains(event.type) {
            Trace.line("remote: dropped \(event.type) on a board another device holds")
            return
        }
        Self.traceIn(event)
        inbound?.yield(event)
        // Opening a board here makes this device its holder, so the Mac and other tabs go read-only on it.
        if case let .openBoard(boardID) = event {
            open = boardID
            held.insert(boardID)
            inbound?.yield(.holdBoard(boardID: boardID, holder: deviceID))
        }
    }

    private func closeAt(_ date: Date, reason: String) {
        deadline?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.close(4401, reason) }
        deadline = item
        queue.asyncAfter(deadline: .now() + max(0, date.timeIntervalSinceNow), execute: item)
    }

    func close(_ code: UInt16, _ reason: String) {
        guard !closed else { return }
        closed = true
        Trace.line("remote: socket closed code=\(code) \(reason)")
        deadline?.cancel()
        inbound?.finish()
        pump?.cancel()
        let events = events, released = held
        Task { for boardID in released { await events(.holdBoard(boardID: boardID, holder: nil)) } }
        let connection = connection
        connection.send(content: RemoteFrames.close(code, reason), contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { _ in connection.cancel() })
        onClosed?()
    }

    private func write(_ bytes: Data) {
        guard !closed else { return }
        connection.send(content: bytes, completion: .contentProcessed { _ in })
    }

    private static func traceIn(_ event: CoreEvent) {
        switch event {
        case let .userText(text, _): Trace.line("remote: words in typed chars=\(text.count)")
        case let .transcript(_, final?, _, _, _): Trace.line("remote: words in spoken chars=\(final.count)")
        case let .speechStarted(id): Trace.line("remote: speech started in id=\(id)")
        case let .speechEnded(id, _): Trace.line("remote: speech ended in id=\(id)")
        case .transcript, .voiceActivity: break
        default: Trace.line("remote: \(event.type) in")
        }
    }

    private static func traceOut(_ command: CoreCommand) {
        switch command {
        case let .speak(id, text, _, _, _): Trace.line("remote: speak out id=\(id) chars=\(text.count)")
        case .cancelSpeech: Trace.line("remote: cancel speech out")
        case let .listen(on, _): Trace.line("remote: listen out on=\(on)")
        case let .turnState(state): Trace.line("remote: turn state out \(state)")
        case .boardOpened, .boards, .boardSync: Trace.line("remote: \(command.type) out")
        default: break
        }
    }
}

private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { defer { done = true }; return !done } }
}
