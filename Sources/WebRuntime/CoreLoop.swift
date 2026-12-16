import Base
import Foundation
import Synchronization

/// `handle` must return promptly and start long work as its own task, or later events wait behind it.
public protocol EngineDriving: AnyObject, Sendable {
    func handle(_ event: CoreEvent) async
    /// Read once, by the loop.
    var commands: AsyncStream<CoreCommand> { get }
}

public struct WebHost: Sendable {
    public let send: @Sendable (CoreCommand) -> Void
    public let bridge: HostBridge
    public let http: HostHTTPClient
    public let webSockets: HostWebSocketConnecting
    public let blobs: HostBlobStore
    public let speaker: HostSpeaker
    public let tracer: HostTracer
    public let productEvents: HostProductEvents
    public let models: CloudModelCaller

    public init(send: @escaping @Sendable (CoreCommand) -> Void, callTimeout: Duration? = .seconds(120)) {
        self.send = send
        bridge = HostBridge(defaultTimeout: callTimeout, send: send)
        http = HostHTTPClient(bridge: bridge)
        webSockets = HostWebSocketConnecting(bridge: bridge)
        blobs = HostBlobStore(bridge: bridge)
        speaker = HostSpeaker(send: send)
        tracer = HostTracer(send: send)
        productEvents = HostProductEvents(send: send)
        models = CloudModelCaller(http: http)
    }

    /// Returns false for events that belong to the engine.
    public func route(_ event: CoreEvent) -> Bool {
        bridge.receive(event) || speaker.receive(event)
    }
}

/// `handle(json:)` and `post` both run on the worker's one thread.
public final class CoreLoop: Sendable {
    public let host: WebHost
    public let engine: any EngineDriving
    private let post: @Sendable (String) -> Void
    private let inbox: AsyncStream<CoreEvent>.Continuation
    private let started = Atomic<Bool>(false)
    private let inboxStream: Mutex<AsyncStream<CoreEvent>?>

    public init(callTimeout: Duration? = .seconds(120),
                post: @escaping @Sendable (String) -> Void,
                makeEngine: (WebHost) -> any EngineDriving) {
        self.post = post
        let host = WebHost(send: { command in post(CoreLoop.encode(command)) }, callTimeout: callTimeout)
        self.host = host
        engine = makeEngine(host)
        let (stream, continuation) = AsyncStream<CoreEvent>.makeStream()
        inbox = continuation
        inboxStream = Mutex(stream)
    }

    /// Call once; later calls do nothing.
    public func start() {
        guard !started.exchange(true, ordering: .relaxed) else { return }
        let engine = engine
        let send = host.send
        Task {
            for await command in engine.commands { send(command) }
        }
        guard let events = inboxStream.withLock({ s -> AsyncStream<CoreEvent>? in defer { s = nil }; return s }) else { return }
        Task {
            for await event in events { await engine.handle(event) }
        }
    }

    public func handle(json: String) {
        let event: CoreEvent
        do {
            event = try CoreProtocol.makeDecoder().decode(CoreEvent.self, from: Data(json.utf8))
        } catch {
            host.send(.trace(["[core] dropped an event that does not decode: \(error)"]))
            return
        }
        handle(event)
    }

    public func handle(_ event: CoreEvent) {
        if host.route(event) { return }
        inbox.yield(event)
    }

    public static func encode(_ command: CoreCommand) -> String {
        do {
            return String(decoding: try CoreProtocol.makeEncoder().encode(command), as: UTF8.self)
        } catch {
            let fallback = CoreCommand.trace(["[core] a command failed to encode: \(error)"])
            return (try? CoreProtocol.makeEncoder().encode(fallback)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }
}
