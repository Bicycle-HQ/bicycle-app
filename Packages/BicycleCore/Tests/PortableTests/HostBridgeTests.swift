import Foundation
import Synchronization
import Testing
@testable import Base
@testable import WebRuntime

// Not a symlink into a root test target: WebRuntime is BicycleCore-only. Bridges here have no
// default timeout: under wasmtime a pending `Task.sleep` keeps the process alive until it fires.

/// Every command the bridge sent, in order.
private final class Outbox: Sendable {
    private let sent = Mutex<[CoreCommand]>([])

    var send: @Sendable (CoreCommand) -> Void { { [self] command in sent.withLock { $0.append(command) } } }
    var all: [CoreCommand] { sent.withLock { $0 } }

    /// The first command matching `match`, waiting (yielding) until one is sent.
    func first<T>(_ match: @escaping (CoreCommand) -> T?) async throws -> T {
        for attempt in 0..<2000 {
            if let found = all.lazy.compactMap(match).first { return found }
            if attempt < 200 { await Task.yield() } else { try await Task.sleep(for: .milliseconds(1)) }
        }
        throw OutboxTimeout()
    }

    func hostCall(_ op: String) async throws -> (id: Int, payload: JSONValue) {
        try await first { command in
            if case let .hostCall(id, o, payload) = command, o == op { return (id, payload) }
            return nil
        }
    }

    func hostStream(_ op: String) async throws -> (id: Int, payload: JSONValue) {
        try await first { command in
            if case let .hostStream(id, o, payload) = command, o == op { return (id, payload) }
            return nil
        }
    }
}

private struct OutboxTimeout: Error {}

struct HostBridgeTests {

    @Test("a call resolves with the ok payload of the reply carrying its callID")
    func callResolves() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        async let reply = bridge.call("storage.get", ["key": "boards/1"])
        let (id, payload) = try await outbox.hostCall("storage.get")
        #expect(payload == ["key": "boards/1"])
        #expect(bridge.pendingCount.calls == 1)
        #expect(bridge.receive(.hostReply(callID: id, result: .ok(["status": 200]))))
        #expect(try await reply == ["status": 200])
        #expect(bridge.pendingCount.calls == 0)
    }

    @Test("replies are matched by callID, whatever order they come in")
    func repliesByID() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        async let first = bridge.call("a")
        async let second = bridge.call("b")
        let a = try await outbox.hostCall("a").id
        let b = try await outbox.hostCall("b").id
        #expect(a != b)
        bridge.receive(.hostReply(callID: b, result: .ok("B")))
        bridge.receive(.hostReply(callID: a, result: .ok("A")))
        #expect(try await first == "A")
        #expect(try await second == "B")
    }

    @Test("an error reply throws HostCallError.failed with the op and message")
    func errorReply() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let reply = Task { try await bridge.call("http.send") }
        let id = try await outbox.hostCall("http.send").id
        bridge.receive(.hostReply(callID: id, result: .error("network down")))
        await #expect(throws: HostCallError.failed(op: "http.send", message: "network down")) { try await reply.value }
        #expect(bridge.pendingCount.calls == 0)
    }

    @Test("cancelling the caller throws CancellationError and sends cancel for the callID; a late reply is dropped")
    func cancelCall() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let task = Task { try await bridge.call("slow") }
        let id = try await outbox.hostCall("slow").id
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let cancel = try await outbox.hostCall("cancel")
        #expect(cancel.payload == ["callID": .number(Double(id))])
        #expect(bridge.pendingCount.calls == 0)
        #expect(bridge.receive(.hostReply(callID: id, result: .ok("late"))))
        #expect(bridge.cancelledEarlyCount == 0, "nothing is remembered once the call returned")
    }

    @Test("a call cancelled before it starts throws, and the bridge forgets its id")
    func cancelledBeforeStart() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await bridge.call("never")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(bridge.pendingCount.calls == 0)
        #expect(bridge.cancelledEarlyCount == 0)
    }

    @Test("the default 120 s timeout pending does not hold shorter sleeps (sliced on WASI)")
    func longTimeoutDoesNotStall() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(send: outbox.send)
        let a = Task { try await bridge.call("slow-a") }
        let b = Task { try await bridge.call("slow-b") }
        _ = try await outbox.hostCall("slow-a")
        _ = try await outbox.hostCall("slow-b")
        let start = ContinuousClock.now
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(1)) }
        let took = ContinuousClock.now - start
        a.cancel(); b.cancel()
        _ = try? await a.value; _ = try? await b.value
        #expect(took < .seconds(2), "twenty 1 ms sleeps took \(took)")
    }

    @Test("a call with no reply within its timeout throws timedOut and sends cancel")
    func timeout() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        await #expect(throws: HostCallError.timedOut(op: "slow")) {
            try await bridge.call("slow", timeout: .milliseconds(20))
        }
        let id = try await outbox.hostCall("slow").id
        #expect(try await outbox.hostCall("cancel").payload == ["callID": .number(Double(id))])
        #expect(bridge.pendingCount.calls == 0)
    }

    @Test("a stream yields its chunks in order and finishes on hostEnd")
    func streamEnds() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let (id, chunks) = bridge.stream("http.lines", ["url": "https://x"])
        #expect(try await outbox.hostStream("http.lines").id == id)
        bridge.receive(.hostChunk(streamID: id, data: "one"))
        bridge.receive(.hostChunk(streamID: id, data: "two"))
        bridge.receive(.hostEnd(streamID: id, error: nil))
        var got: [String] = []
        for try await chunk in chunks { got.append(chunk) }
        #expect(got == ["one", "two"])
        #expect(bridge.pendingCount.streams == 0)
        #expect(!outbox.all.contains { if case let .hostCall(_, op, _) = $0 { op == "cancel" } else { false } })
    }

    @Test("a stream ended with an error throws it after the chunks before it")
    func streamError() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let (id, chunks) = bridge.stream("ws.open")
        bridge.receive(.hostChunk(streamID: id, data: "frame"))
        bridge.receive(.hostEnd(streamID: id, error: "socket closed"))
        var got: [String] = []
        await #expect(throws: HostCallError.failed(op: "ws.open", message: "socket closed")) {
            for try await chunk in chunks { got.append(chunk) }
        }
        #expect(got == ["frame"])
    }

    @Test("a reader that stops early sends cancel for the streamID; later chunks are dropped")
    func streamCancel() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let (id, chunks) = bridge.stream("http.bytes")
        let reader = Task {
            for try await _ in chunks {}
        }
        try await Task.sleep(for: .milliseconds(5))
        reader.cancel()
        _ = try? await reader.value
        #expect(try await outbox.hostCall("cancel").payload == ["streamID": .number(Double(id))])
        #expect(bridge.pendingCount.streams == 0)
        #expect(bridge.receive(.hostChunk(streamID: id, data: "late")))
    }

    @Test("receive leaves every event that is not a host answer to the engine")
    func otherEvents() {
        let bridge = HostBridge(send: { _ in })
        #expect(!bridge.receive(.speechStarted(id: "s")))
        #expect(!bridge.receive(.userText(text: "hi", boardID: UUID())))
    }
}

struct HostPortsTests {

    @Test("HostHTTPClient.send sends the request with a base64 body and decodes the reply's")
    func httpSend() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let client = HostHTTPClient(bridge: bridge)
        var request = HTTPRequest(url: URL(string: "https://cloud.example/v1/x")!, method: "POST", body: Data("hi".utf8))
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        async let response = client.send(request)
        let (id, payload) = try await outbox.hostCall("http.send")
        #expect(payload["method"] == "POST")
        #expect(payload["url"] == "https://cloud.example/v1/x")
        #expect(payload["body"] == .string(Data("hi".utf8).base64EncodedString()))
        #expect(payload["headers"]?["content-type"] == "application/json")
        bridge.receive(.hostReply(callID: id, result: .ok([
            "status": 201, "headers": ["x-a": "1"], "body": .string(Data("done".utf8).base64EncodedString()),
        ])))
        let reply = try await response
        #expect(reply.status == 201)
        #expect(reply.headers == ["x-a": "1"])
        #expect(reply.body == Data("done".utf8))
    }

    @Test("HostHTTPClient.openLines reads the head from the first chunk and cuts text chunks into lines")
    func httpLines() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let client = HostHTTPClient(bridge: bridge)
        async let opened = client.openLines(HTTPRequest(url: URL(string: "https://cloud.example/sse")!))
        let id = try await outbox.hostStream("http.lines").id
        bridge.receive(.hostChunk(streamID: id, data: #"{"status":200,"headers":{"content-type":"text/event-stream"}}"#))
        let response = try await opened
        #expect(response.status == 200)
        bridge.receive(.hostChunk(streamID: id, data: "data: a\n\ndata: b"))
        bridge.receive(.hostChunk(streamID: id, data: "c\r\ndata: [DONE]"))
        bridge.receive(.hostEnd(streamID: id, error: nil))
        var lines: [String] = []
        for try await line in response.body { lines.append(line) }
        #expect(lines == ["data: a", "data: bc", "data: [DONE]"])
    }

    @Test("HostHTTPClient.openLines throws the host's error when the stream ends before its head")
    func httpLinesFailsBeforeHead() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let client = HostHTTPClient(bridge: bridge)
        let opened = Task { try await client.openLines(HTTPRequest(url: URL(string: "https://cloud.example/sse")!)) }
        let id = try await outbox.hostStream("http.lines").id
        bridge.receive(.hostEnd(streamID: id, error: "Failed to fetch"))
        await #expect(throws: HostCallError.failed(op: "http.lines", message: "Failed to fetch")) { try await opened.value }
    }

    @Test("CloudModelCaller reads a chat-completions SSE reply from Bicycle Cloud, with no Authorization header")
    func cloudModelCall() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let caller = CloudModelCaller(http: HostHTTPClient(bridge: bridge))
        let call = try CloudModelCaller.cloudRequest(base: "https://cloud.example",
                                                     body: ["model": "fast", "messages": [["role": "user", "content": "hi"]]])
        #expect(call.request.url.absoluteString == "https://cloud.example/v1/chat/completions")
        #expect(call.request.value(forHTTPHeaderField: "Authorization") == nil)
        async let reply = caller.call(call)
        let id = try await outbox.hostStream("http.lines").id
        bridge.receive(.hostChunk(streamID: id, data: #"{"status":200,"headers":{}}"#))
        bridge.receive(.hostChunk(streamID: id, data: """
        data: {"choices":[{"delta":{"content":"Hel"}}]}
        data: {"choices":[{"delta":{"content":"lo"},"finish_reason":"stop"}]}
        data: [DONE]

        """))
        bridge.receive(.hostEnd(streamID: id, error: nil))
        let result = await reply
        #expect(try result.get().text == "Hello")
        #expect(try result.get().stopReason == "stop")
    }

    @Test("HostBlobStore reads null as nil, writes base64 and never sends an invalid key")
    func blobStore() async throws {
        let outbox = Outbox()
        let bridge = HostBridge(defaultTimeout: nil, send: outbox.send)
        let store = HostBlobStore(bridge: bridge)
        async let missing = store.read("boards/1.json")
        let read = try await outbox.hostCall("blob.read")
        bridge.receive(.hostReply(callID: read.id, result: .ok(["data": nil])))
        #expect(try await missing == nil)

        async let written: Void = store.write(Data("x".utf8), key: "boards/1.json")
        let write = try await outbox.hostCall("blob.write")
        #expect(write.payload == ["key": "boards/1.json", "data": .string(Data("x".utf8).base64EncodedString())])
        bridge.receive(.hostReply(callID: write.id, result: .ok(nil)))
        try await written

        await #expect(throws: BlobStoreError.invalidKey("../x")) { try await store.read("../x") }
    }

    @Test("HostSpeaker sends speak and returns what the host reports heard; speechStarted reports every part once")
    func speaker() async throws {
        let outbox = Outbox()
        let speaker = HostSpeaker(send: outbox.send)
        let started = Mutex<[Int]>([])
        let utterance = Utterance(parts: [SpeechChunk(text: "One.", isMidSentence: false),
                                          SpeechChunk(text: "Two.", isMidSentence: false)], owner: "walk")
        async let heard = speaker.say(utterance, as: .aside,
                                      onPartStarted: { index in started.withLock { $0.append(index) } }, proceed: nil)
        let (id, text, kind, owner) = try await outbox.first { command -> (String, String, String, String)? in
            if case let .speak(id, text, kind, owner) = command { return (id, text, kind, owner) }
            return nil
        }
        #expect(text == "One. Two.")
        #expect(kind == "aside")
        #expect(owner == "walk")
        #expect(speaker.receive(.speechStarted(id: id)))
        #expect(speaker.receive(.speechStarted(id: id)))
        #expect(started.withLock { $0 } == [0, 1])
        let reported = Heard(parts: [(text: "One.", playback: nil)])
        #expect(speaker.receive(.speechEnded(id: id, heard: reported)))
        #expect(await heard == reported)
        #expect(speaker.receive(.speechEnded(id: id, heard: reported)), "a repeat for its id is dropped here, not passed on")
        #expect(!speaker.receive(.speechEnded(id: "reply-1", heard: reported)), "another player's id is passed on")
    }

    @Test("HostSpeaker: a speechEnded for a line whose caller gave up is dropped here")
    func speakerCancelled() async throws {
        let outbox = Outbox()
        let speaker = HostSpeaker(send: outbox.send)
        let task = Task { await speaker.say(Utterance("Hello."), as: .aside) }
        let id = try await outbox.first { command -> String? in
            if case let .speak(id, _, _, _) = command { return id }
            return nil
        }
        task.cancel()
        _ = await task.value
        #expect(speaker.receive(.speechEnded(id: id, heard: Heard(parts: []))), "taken, so it reaches no other player")
    }

    @Test("HostTracer batches lines into one trace command")
    func tracer() async throws {
        let outbox = Outbox()
        let tracer = HostTracer(maxBatch: 3, delay: .milliseconds(50), send: outbox.send)
        tracer.write("[canvas] a\n")
        tracer.write("[canvas] b\n")
        #expect(outbox.all.isEmpty)
        tracer.write("[canvas] c\n")
        #expect(outbox.all == [.trace(["[canvas] a", "[canvas] b", "[canvas] c"])])
        tracer.write("[canvas] d\n")
        tracer.flush()
        #expect(outbox.all.last == .trace(["[canvas] d"]))
    }
}

/// An engine that records what reaches it and asks the host one thing.
private final class RecordingEngine: EngineDriving {
    let commands: AsyncStream<CoreCommand>
    let output: AsyncStream<CoreCommand>.Continuation
    let seen = Mutex<[CoreEvent]>([])
    let host: WebHost

    init(host: WebHost) {
        self.host = host
        (commands, output) = AsyncStream<CoreCommand>.makeStream()
    }

    func handle(_ event: CoreEvent) async {
        seen.withLock { $0.append(event) }
        if case .userText = event {
            let reply = (try? await host.bridge.call("echo.ping")) ?? .null
            output.yield(.caption("pong \(reply.stringValue ?? "?")"))
        }
    }
}

struct CoreLoopTests {

    @Test("the loop decodes events, answers host replies itself and posts engine commands as envelopes")
    func loop() async throws {
        let posted = Mutex<[String]>([])
        let loop = CoreLoop(callTimeout: nil, post: { json in posted.withLock { $0.append(json) } }) { RecordingEngine(host: $0) }
        loop.start()
        let engine = try #require(loop.engine as? RecordingEngine)
        let decoder = CoreProtocol.makeDecoder()
        func commands() -> [CoreCommand] {
            posted.withLock { $0 }.compactMap { try? decoder.decode(CoreCommand.self, from: Data($0.utf8)) }
        }

        loop.handle(json: #"{"v":1,"type":"userText","body":{"text":"hi","boardID":"00000000-0000-0000-0000-000000000001"}}"#)
        var callID: Int?
        for _ in 0..<2000 where callID == nil {
            callID = commands().lazy.compactMap { if case let .hostCall(id, "echo.ping", _) = $0 { id } else { nil } }.first
            try await Task.sleep(for: .milliseconds(1))
        }
        let id = try #require(callID)
        loop.handle(json: #"{"v":1,"type":"hostReply","body":{"callID":\#(id),"ok":"ok"}}"#)
        for _ in 0..<2000 where !commands().contains(.caption("pong ok")) {
            try await Task.sleep(for: .milliseconds(1))
        }
        #expect(commands().contains(.caption("pong ok")))
        #expect(engine.seen.withLock { $0.map(\.type) } == ["userText"])

        loop.handle(json: "not json")
        #expect(commands().contains { if case let .trace(lines) = $0 { lines.first?.contains("does not decode") == true } else { false } })
    }
}
