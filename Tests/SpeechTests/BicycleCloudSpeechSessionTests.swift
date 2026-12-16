import Foundation
import Testing
@testable import Base
@testable import Stage

/// The session-scoped Bicycle Cloud streaming session, without a server.
struct BicycleCloudSpeechSessionTests {

    // MARK: Doubles

    /// A socket whose inbound messages the test pushes by hand.
    final class FakeSocket: BicycleSpeechSocket, @unchecked Sendable {
        struct Closed: Error {}

        private let lock = NSLock()
        private var sent: [String] = []
        private var inbox: [BicycleSocketMessage] = []
        private var waiter: CheckedContinuation<BicycleSocketMessage, Error>?
        private var closed = false
        private var closedNormally: Bool?

        var sentMessages: [String] {
            lock.lock(); defer { lock.unlock() }
            return sent
        }

        var wasClosed: Bool {
            lock.lock(); defer { lock.unlock() }
            return closed
        }

        func send(_ text: String) async throws {
            // Through a synchronous helper because Swift 6 makes `NSLock.lock` unavailable directly inside an
            // async body.
            guard record(text) else { throw Closed() }
        }

        private func record(_ text: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return false }
            sent.append(text)
            return true
        }

        func receive() async throws -> BicycleSocketMessage {
            try await withCheckedThrowingContinuation { continuation in
                lock.lock()
                if !inbox.isEmpty {
                    let message = inbox.removeFirst()
                    lock.unlock()
                    continuation.resume(returning: message)
                } else if closed {
                    lock.unlock()
                    continuation.resume(throwing: Closed())
                } else {
                    waiter = continuation
                    lock.unlock()
                }
            }
        }

        func close(normally: Bool) {
            lock.lock()
            closed = true
            closedNormally = normally
            let pending = waiter
            waiter = nil
            lock.unlock()
            pending?.resume(throwing: Closed())
        }

        /// Hands the session one inbound frame, as the server would.
        func push(_ message: BicycleSocketMessage) {
            lock.lock()
            let pending = waiter
            waiter = nil
            if pending == nil { inbox.append(message) }
            lock.unlock()
            pending?.resume(returning: message)
        }

        func pushEvent(_ json: String) { push(.text(json)) }

        /// `response.started` for one reply — the frame that, per rule 6 of the contract, is what makes this
        /// reply's binary frames playable.
        func pushResponseStarted(reply: Int, sampleRate: Int = 24_000, channels: Int = 1) {
            pushEvent(#"{"type":"response.started","reply":\#(reply),"audio":{"encoding":"pcm_s16le","sample_rate":\#(sampleRate),"channels":\#(channels)}}"#)
        }

        func pushReplyDone(reply: Int, reason: String = "stop", message: String? = nil) {
            if let message {
                pushEvent(#"{"type":"reply.done","reply":\#(reply),"reason":"\#(reason)","message":"\#(message)"}"#)
            } else {
                pushEvent(#"{"type":"reply.done","reply":\#(reply),"reason":"\#(reason)"}"#)
            }
        }
    }

    final class FakeOpener: BicycleSpeechSocketOpening, @unchecked Sendable {
        private let lock = NSLock()
        private var sockets: [FakeSocket] = []
        private let available: Bool

        init(available: Bool = true) { self.available = available }

        var opened: [FakeSocket] {
            lock.lock(); defer { lock.unlock() }
            return sockets
        }

        func openSocket() -> (any BicycleSpeechSocket)? {
            guard available else { return nil }
            let socket = FakeSocket()
            lock.lock(); sockets.append(socket); lock.unlock()
            return socket
        }
    }

    /// A speaker that holds every scheduled buffer until the test says it played, which is the only way to
    /// test a tail that has not left yet.
    final class FakeSink: BicycleAudioSink, @unchecked Sendable {
        private let lock = NSLock()
        private var pending: [@Sendable () -> Void] = []
        private var samples: [[Float]] = []
        private var format: BicycleAudioFormat?
        private var started = false
        private var stops = 0
        /// How long `stop` blocks.
        private var delay: TimeInterval = 0
        var stopDelay: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return delay }
            set { lock.lock(); delay = newValue; lock.unlock() }
        }

        var scheduledSamples: [[Float]] {
            lock.lock(); defer { lock.unlock() }
            return samples
        }

        var preparedFormat: BicycleAudioFormat? {
            lock.lock(); defer { lock.unlock() }
            return format
        }

        var didStart: Bool {
            lock.lock(); defer { lock.unlock() }
            return started
        }

        var stopCount: Int {
            lock.lock(); defer { lock.unlock() }
            return stops
        }

        func prepare(format newFormat: BicycleAudioFormat) throws {
            lock.lock(); format = newFormat; lock.unlock()
        }

        func schedule(samples newSamples: [Float], onPlayed: @escaping @Sendable () -> Void) {
            lock.lock()
            samples.append(newSamples)
            pending.append(onPlayed)
            lock.unlock()
        }

        func startIfNeeded() {
            lock.lock(); started = true; lock.unlock()
        }

        func stop() {
            let delay = stopDelay
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            lock.lock()
            stops += 1
            started = false
            pending.removeAll()
            lock.unlock()
        }

        /// Reports the oldest `count` buffers the device holds as played, the way a barge-in finds a reply
        /// part-way through.
        func drainFirst(_ count: Int) {
            lock.lock()
            let callbacks = Array(pending.prefix(count))
            pending.removeFirst(min(count, pending.count))
            lock.unlock()
            for callback in callbacks { callback() }
        }

        /// Reports every buffer the device still holds as played.
        func drain() {
            lock.lock()
            let callbacks = pending
            pending.removeAll()
            lock.unlock()
            for callback in callbacks { callback() }
        }
    }

    // MARK: Helpers

    /// Little-endian 16-bit PCM for `samples`, as Bicycle now sends it.
    static func pcm16(_ samples: [Int16]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for sample in samples {
            let bits = UInt16(bitPattern: sample)
            data.append(UInt8(bits & 0xFF))
            data.append(UInt8(bits >> 8))
        }
        return data
    }

    /// Polls `condition` because the session's receive loop runs on its own task: a test that asserted
    /// straight after `push` would be racing it.
    static func waitUntil(_ label: String, _ condition: @escaping @Sendable () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("timed out waiting for \(label)")
    }

    static func openedSocket(_ opener: FakeOpener, index: Int = 0) async throws -> FakeSocket {
        try await waitUntil("socket \(index) to be opened") { opener.opened.count > index }
        return try #require(opener.opened.indices.contains(index) ? opener.opened[index] : nil)
    }

    /// Answers the `saral.tts.v2` handshake for whichever socket the session has just opened.
    @discardableResult
    static func serveHandshake(_ opener: FakeOpener, index: Int = 0,
                               voice: String = "diana") async throws -> FakeSocket {
        let socket = try await openedSocket(opener, index: index)
        socket.pushEvent(#"{"type":"session.created"}"#)
        socket.pushEvent(#"{"type":"session.configured","voice":"\#(voice)"}"#)
        return socket
    }

    /// `connect`, with the handshake served concurrently.
    @discardableResult
    static func connect(_ session: BicycleCloudSpeechSession, _ opener: FakeOpener,
                        index: Int = 0, voice: String = "diana") async throws -> FakeSocket {
        async let connected = session.connect(voice: voice)
        let socket = try await serveHandshake(opener, index: index, voice: voice)
        #expect(await connected)
        return socket
    }

    /// `beginReply` on a session that is not connected yet, with the handshake served concurrently — the lazy
    /// path requirement 2 describes.
    @discardableResult
    static func beginFirstReply(_ session: BicycleCloudSpeechSession, _ opener: FakeOpener,
                                index: Int = 0, voice: String = "diana",
                                onStart: @escaping @Sendable () -> Void = {}) async throws
        -> FakeSocket {
        async let opened = session.beginReply(voice: voice, onStart: onStart)
        let socket = try await serveHandshake(opener, index: index, voice: voice)
        #expect(await opened)
        try await waitUntil("reply.start") {
            socket.sentMessages.contains { $0.contains(#""type":"reply.start""# ) }
        }
        return socket
    }

    // MARK: The session socket

    @Test("connect handshakes the session, sends session.start, and opens exactly one socket")
    func connectOpensOneSessionSocket() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())

        let socket = try await Self.connect(session, opener, voice: "nora")

        #expect(socket.sentMessages.first == #"{"type":"session.start","voice":"nora"}"#)
        #expect(opener.opened.count == 1)
    }

    @Test("two replies share one socket, numbered from one, each with its own sequence from zero")
    func repliesShareTheSessionSocket() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let socket = try await Self.connect(session, opener)
        let firstEnded = Counter()

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        await session.enqueue(SpeechChunk(text: "First reply.", isMidSentence: false))
        await session.finish(onPlaybackFinished: { firstEnded.bump() })
        socket.pushResponseStarted(reply: 1)
        socket.pushReplyDone(reply: 1)
        // Waited for, rather than assumed: a `reply.start` while reply 1 is still open is legal (rule 2) but
        // would put an implicit `response.cancel` between the two replies this test is reading.
        try await Self.waitUntil("reply 1 to end") { firstEnded.value == 1 }

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        await session.enqueue(SpeechChunk(text: "Second reply.", isMidSentence: false))
        await session.finish(onPlaybackFinished: {})

        // One socket for the whole mic session, and the reply number is what tells the two replies apart on it.
        #expect(opener.opened.count == 1)
        let sent = socket.sentMessages
        #expect(sent[0] == #"{"type":"session.start","voice":"diana"}"#)
        #expect(sent[1] == #"{"type":"reply.start","reply":1}"#)
        #expect(sent[2] == #"{"type":"input_text.append","reply":1,"sequence":0,"text":"First reply."}"#)
        #expect(sent[3] == #"{"type":"input_text.end","reply":1,"sequence":1}"#)
        #expect(sent[4] == #"{"type":"reply.start","reply":2}"#)
        // Sequence restarts at 0 for the new reply, per the contract.
        #expect(sent[5] == #"{"type":"input_text.append","reply":2,"sequence":0,"text":"Second reply."}"#)
        #expect(sent[6] == #"{"type":"input_text.end","reply":2,"sequence":1}"#)
    }

    @Test("beginReply connects by itself when there is no session socket yet")
    func beginReplyConnectsLazily() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())

        let socket = try await Self.beginFirstReply(session, opener, voice: "nora")

        #expect(socket.sentMessages[0] == #"{"type":"session.start","voice":"nora"}"#)
        #expect(socket.sentMessages[1] == #"{"type":"reply.start","reply":1}"#)
        #expect(opener.opened.count == 1)
    }

    @Test("a socket that died is replaced on the next reply, once, and numbering restarts")
    func deadSocketReconnectsOnce() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let first = try await Self.beginFirstReply(session, opener)

        // The server restarted, or the network dropped.
        first.close(normally: false)

        async let opened = session.beginReply(voice: "diana", onStart: {})
        let second = try await Self.serveHandshake(opener, index: 1)
        #expect(await opened)

        #expect(opener.opened.count == 2)
        #expect(second.sentMessages[0] == #"{"type":"session.start","voice":"diana"}"#)
        // Reply numbers are per socket, so the replacement starts again at 1.
        #expect(second.sentMessages[1] == #"{"type":"reply.start","reply":1}"#)
    }

    @Test("a session that cannot connect returns false, so the system voice can answer")
    func connectFailureReturnsFalse() async throws {
        let session = BicycleCloudSpeechSession(opener: FakeOpener(available: false), sink: FakeSink())

        #expect(await session.connect(voice: "diana") == false)
        #expect(await session.beginReply(voice: "diana", onStart: {}) == false)
    }

    @Test("disconnect closes the socket and stops the speaker")
    func disconnectClosesTheSocket() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.connect(session, opener)

        await session.disconnect()

        #expect(socket.wasClosed)
        #expect(sink.stopCount >= 1)
    }

    @Test("session.voice is sent when the Settings voice changes, and only then")
    func voiceChangeIsSentOnce() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let socket = try await Self.connect(session, opener, voice: "diana")

        await session.setVoice("diana")
        #expect(socket.sentMessages.count == 1)

        await session.setVoice("nora")
        #expect(socket.sentMessages.last == #"{"type":"session.voice","voice":"nora"}"#)

        await session.setVoice("nora")
        #expect(socket.sentMessages.count == 2)
    }

    // MARK: Wire protocol

    @Test("appends are numbered from zero, by one, and input_text.end takes the next number")
    func sequenceNumbering() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let socket = try await Self.beginFirstReply(session, opener)

        await session.enqueue(SpeechChunk(text: "First.", isMidSentence: false))
        await session.enqueue(SpeechChunk(text: "Second.", isMidSentence: false))
        await session.enqueue(SpeechChunk(text: "Third.", isMidSentence: false))
        await session.finish(onPlaybackFinished: {})

        let sent = socket.sentMessages
        #expect(sent.count == 6)
        #expect(sent[2] == #"{"type":"input_text.append","reply":1,"sequence":0,"text":"First."}"#)
        #expect(sent[3] == #"{"type":"input_text.append","reply":1,"sequence":1,"text":"Second."}"#)
        #expect(sent[4] == #"{"type":"input_text.append","reply":1,"sequence":2,"text":"Third."}"#)
        #expect(sent[5] == #"{"type":"input_text.end","reply":1,"sequence":3}"#)
    }

    @Test("text is normalised on the wire, and whitespace-only text is never appended")
    func normalisesTextAndSkipsEmpty() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let socket = try await Self.beginFirstReply(session, opener)

        // Nari's tokenizer refuses a fragment that opens with whitespace, so the leading newline here is the
        // actual defect this guards.
        await session.enqueue(SpeechChunk(text: "\n  Here it is.  ", isMidSentence: false))
        await session.enqueue(SpeechChunk(text: "   \n ", isMidSentence: false))
        await session.enqueue(SpeechChunk(text: "And this.", isMidSentence: false))

        let sent = socket.sentMessages
        // A trailing space survives, because `speakableText` is written for a stream that will be
        // concatenated and the word boundary between this chunk and the next is real.
        #expect(sent[2] == #"{"type":"input_text.append","reply":1,"sequence":0,"text":"Here it is. "}"#)
        // The skipped chunk must not burn a sequence number: the server counts appends and a gap would
        // desynchronise every later one.
        #expect(sent[3] == #"{"type":"input_text.append","reply":1,"sequence":1,"text":"And this."}"#)
        #expect(sent.count == 4)
    }

    // MARK: Audio

    @Test("onStart fires when the first frame reaches the device, not when the socket opens")
    func onStartWaitsForAudio() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let started = Counter()

        let socket = try await Self.beginFirstReply(session, opener, onStart: { started.bump() })
        await session.enqueue(SpeechChunk(text: "Hello.", isMidSentence: false))

        // Connected, text accepted, no PCM yet: nothing audible happened.
        try await Task.sleep(for: .milliseconds(50))
        #expect(started.value == 0)
        #expect(!sink.didStart)

        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([0, 16_384, -16_384, 32_767])))

        try await Self.waitUntil("first audio frame") { started.value == 1 }
        #expect(sink.didStart)
        #expect(sink.scheduledSamples.count == 1)
    }

    @Test("binary before this reply's response.started is dropped, not played")
    func binaryBeforeResponseStartedIsDropped() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)

        // Rule 6: a frame that arrives before the server has said which reply it belongs to belongs to
        // nothing this session can attribute.
        socket.push(.binary(Self.pcm16([1, 2, 3, 4])))
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.scheduledSamples.isEmpty)

        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([5, 6])))
        try await Self.waitUntil("the first playable frame") { sink.scheduledSamples.count == 1 }
        #expect(sink.scheduledSamples[0].count == 2)
    }

    @Test("PCM16LE bytes become normalised float samples")
    func pcmConversion() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)

        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([0, 32_767, -32_768])))
        try await Self.waitUntil("a scheduled buffer") { sink.scheduledSamples.count == 1 }

        let samples = try #require(sink.scheduledSamples.first)
        #expect(samples.count == 3)
        #expect(abs(samples[0]) < 0.0001)
        #expect(abs(samples[1] - 1) < 0.0001)
        #expect(abs(samples[2] + 1) < 0.0001)
    }

    @Test("a sample split across two binary frames is reassembled, not dropped")
    func oddByteCarriesToTheNextFrame() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)
        socket.pushResponseStarted(reply: 1)

        // Three samples' worth of bytes, cut mid-sample: a WebSocket frame boundary has no reason to land on
        // a 16-bit boundary.
        let whole = Self.pcm16([1_000, -2_000, 3_000])
        socket.push(.binary(whole.prefix(3)))
        try await Self.waitUntil("the first partial frame") { sink.scheduledSamples.count == 1 }
        #expect(sink.scheduledSamples[0].count == 1)

        socket.push(.binary(whole.suffix(from: 3)))
        try await Self.waitUntil("the rest of the frame") { sink.scheduledSamples.count == 2 }
        #expect(sink.scheduledSamples[1].count == 2)

        let all = sink.scheduledSamples.flatMap { $0 }
        #expect(abs(all[1] - Float(-2_000) / 32_768) < 0.0001)
        #expect(abs(all[2] - Float(3_000) / 32_768) < 0.0001)
    }

    @Test("a half sample left over from one reply does not shift the next reply's audio")
    func carryDoesNotLeakAcrossReplies() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)
        socket.pushResponseStarted(reply: 1)

        // Ends mid-sample: one whole sample plays, one byte is carried.
        socket.push(.binary(Self.pcm16([1_000, -2_000]).prefix(3)))
        try await Self.waitUntil("reply 1's frame") { sink.scheduledSamples.count == 1 }

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        socket.pushResponseStarted(reply: 2)
        socket.push(.binary(Self.pcm16([777])))
        try await Self.waitUntil("reply 2's frame") { sink.scheduledSamples.count == 2 }

        // One sample, and the right one: the stale byte would have made this two bytes of something else.
        let second = sink.scheduledSamples[1]
        #expect(second.count == 1)
        #expect(abs(second[0] - Float(777) / 32_768) < 0.0001)
    }

    @Test("the sample rate and channel count come from response.started, not from a constant")
    func honoursAnnouncedFormat() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)

        socket.pushResponseStarted(reply: 1, sampleRate: 44_100, channels: 2)
        socket.push(.binary(Self.pcm16([0, 0])))

        try await Self.waitUntil("a prepared sink") { sink.preparedFormat != nil }
        #expect(sink.preparedFormat?.sampleRate == 44_100)
        #expect(sink.preparedFormat?.channels == 2)
    }

    // MARK: Cancellation

    @Test("barge-in sends response.cancel for this reply, stops the speaker, and keeps the socket")
    func cancelSendsTheCancelMessage() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "A long answer.", isMidSentence: false))
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2, 3, 4])))
        try await Self.waitUntil("audio to start") { sink.didStart }

        await session.cancel()

        #expect(socket.sentMessages.contains(#"{"type":"response.cancel","reply":1}"#))
        // The conversation is not over — the socket carries the next reply.
        #expect(!socket.wasClosed)
        #expect(sink.stopCount >= 1)
    }

    @Test("frames that arrive after a cancel are discarded until the next reply starts")
    func lateFramesAreDiscarded() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let socket = try await Self.beginFirstReply(session, opener)
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2])))
        try await Self.waitUntil("the first frame") { sink.scheduledSamples.count == 1 }

        await session.cancel()
        let afterCancel = sink.scheduledSamples.count

        // These are those frames.
        socket.push(.binary(Self.pcm16([3, 4])))
        socket.push(.binary(Self.pcm16([5, 6])))
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.scheduledSamples.count == afterCancel)

        // A new reply on the same socket is audible again, but only once the server has said so.
        #expect(await session.beginReply(voice: "diana", onStart: {}))
        socket.push(.binary(Self.pcm16([7, 8])))
        try await Task.sleep(for: .milliseconds(60))
        #expect(sink.scheduledSamples.count == afterCancel)

        socket.pushResponseStarted(reply: 2)
        socket.push(.binary(Self.pcm16([9, 10])))
        try await Self.waitUntil("reply 2's audio") {
            sink.scheduledSamples.count == afterCancel + 1
        }
    }

    // MARK: Reply-level failure

    @Test("reply.done error fails only that reply — the next one runs on the same socket")
    func replyErrorLeavesTheSocketUp() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "One.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "One.")) { reports.add($0) }

        socket.pushReplyDone(reply: 1, reason: "error", message: "Nari refused")
        try await Self.waitUntil("the reply to be reported cut") { reports.all.count == 1 }
        #expect(reports.all[0].outcome == .cut)
        #expect(!socket.wasClosed)

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        await session.enqueue(SpeechChunk(text: "Two.", isMidSentence: false))
        #expect(opener.opened.count == 1)
        #expect(socket.sentMessages.contains(#"{"type":"reply.start","reply":2}"#))
        #expect(socket.sentMessages.contains(
            #"{"type":"input_text.append","reply":2,"sequence":0,"text":"Two."}"#))
    }

    // MARK: The one-shot Bool contract

    @Test("nothing to say returns true and opens no socket at all")
    func emptyTextNeverOpensASocket() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())

        let spoke = await session.speakOnce(
            SpeechChunk(text: "  \n ", isMidSentence: false), voice: "diana", onStart: {})

        #expect(spoke)
        #expect(opener.opened.isEmpty)
    }

    @Test("no endpoint returns false so the caller can use the system voice")
    func unavailableEndpointReturnsFalse() async throws {
        let session = BicycleCloudSpeechSession(opener: FakeOpener(available: false), sink: FakeSink())
        let spoke = await session.speakOnce(
            SpeechChunk(text: "Hello.", isMidSentence: false), voice: "diana", onStart: {})
        #expect(!spoke)
    }

    @Test("the audition opens a session of its own for one chunk and closes it")
    func speakOnceOwnsItsSession() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let chunk = SpeechChunk(text: "Hello.", isMidSentence: false)

        async let spoke = session.speakOnce(chunk, voice: "nora", onStart: {})
        let socket = try await Self.serveHandshake(opener, voice: "nora")
        try await Self.waitUntil("input_text.end") { socket.sentMessages.count >= 4 }
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2])))
        try await Self.waitUntil("a scheduled buffer") { sink.scheduledSamples.count == 1 }
        socket.pushReplyDone(reply: 1)
        try await Task.sleep(for: .milliseconds(30))
        sink.drain()

        #expect(await spoke == true)
        #expect(socket.sentMessages[0] == #"{"type":"session.start","voice":"nora"}"#)
        #expect(socket.sentMessages[1] == #"{"type":"reply.start","reply":1}"#)
        // There is no mic session behind an audition: the socket it opened is the socket it must close.
        try await Self.waitUntil("the audition's socket to close") { socket.wasClosed }
    }

    @Test("a reply error before any audio returns false")
    func errorBeforeAudioReturnsFalse() async throws {
        let opener = FakeOpener()
        let session = BicycleCloudSpeechSession(opener: opener, sink: FakeSink())
        let chunk = SpeechChunk(text: "Hello.", isMidSentence: false)

        async let spoke = session.speakOnce(chunk, voice: "diana", onStart: {})
        let socket = try await Self.serveHandshake(opener)
        try await Self.waitUntil("input_text.end") { socket.sentMessages.count >= 4 }
        socket.pushReplyDone(reply: 1, reason: "error", message: "voice not found")

        #expect(await spoke == false)
    }

    @Test("a deliberate interruption returns true — the fallback voice must not speak over Stop")
    func interruptionReturnsTrue() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let chunk = SpeechChunk(text: "Hello.", isMidSentence: false)

        async let spoke = session.speakOnce(chunk, voice: "diana", onStart: {})
        let socket = try await Self.serveHandshake(opener)
        try await Self.waitUntil("reply.start") { socket.sentMessages.count >= 2 }
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2, 3, 4])))
        try await Self.waitUntil("audio to start") { sink.didStart }
        await session.cancel()

        #expect(await spoke == true)
    }

    @Test("a reply that plays to the end returns true")
    func completedReplyReturnsTrue() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let chunk = SpeechChunk(text: "Hello.", isMidSentence: false)

        async let spoke = session.speakOnce(chunk, voice: "diana", onStart: {})
        let socket = try await Self.serveHandshake(opener)
        try await Self.waitUntil("reply.start") { socket.sentMessages.count >= 2 }
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2, 3, 4])))
        try await Self.waitUntil("a scheduled buffer") { sink.scheduledSamples.count == 1 }
        socket.pushReplyDone(reply: 1)
        try await Task.sleep(for: .milliseconds(30))
        sink.drain()

        #expect(await spoke == true)
    }

    // MARK: The reply tail

    @Test("finishReply returns before the tail, and onPlaybackFinished waits for it")
    func finishDoesNotBlockOnTheTail() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let finished = Counter()

        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Hello.", isMidSentence: false))
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2, 3, 4])))
        try await Self.waitUntil("a scheduled buffer") { sink.scheduledSamples.count == 1 }

        // The mic and the barge-in path stay live while this drains, so this call has to come back with a
        // buffer still in the device.
        await session.finish(onPlaybackFinished: { finished.bump() })
        #expect(finished.value == 0)

        socket.pushReplyDone(reply: 1)
        try await Task.sleep(for: .milliseconds(30))
        #expect(finished.value == 0)

        sink.drain()
        try await Self.waitUntil("the tail to leave the player") { finished.value == 1 }
    }

    @Test("every enqueued text is reported once, complete when it played and cut when it did not")
    func reportsOnePlaybackPerEnqueue() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()

        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "One.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "One.")) { reports.add($0) }
        await session.enqueue(SpeechChunk(text: "Two.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Two.")) { reports.add($0) }
        socket.pushResponseStarted(reply: 1)
        socket.push(.binary(Self.pcm16([1, 2])))
        try await Self.waitUntil("a scheduled buffer") { sink.scheduledSamples.count == 1 }

        await session.cancel()
        try await Self.waitUntil("two reports") { reports.all.count == 2 }
        #expect(reports.all.allSatisfy { $0.outcome == .cut })
        #expect(Set(reports.all.map(\.id)) == [1, 2])
    }

    // MARK: Heard text from played time (Nari has no word timestamps)

    /// `count` buffers of `seconds` each of 24 kHz mono silence.
    static func pushAudio(_ socket: FakeSocket, buffers count: Int, seconds: Double) {
        let samples = Int(24_000 * seconds)
        for _ in 0..<count {
            socket.push(.binary(Self.pcm16([Int16](repeating: 0, count: samples))))
        }
    }

    @Test("a reply cut after one second reports the frames it played and a heard prefix cut at a word")
    func cutReplyReportsPlayedTimeAndHeardPrefix() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        // 44 characters over 4 s of audio: 11 characters a second.
        let text = "The quick brown fox jumps over the lazy dog."
        await session.enqueue(SpeechChunk(text: text, isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: text)) { reports.add($0) }
        await session.finish(onPlaybackFinished: {})
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 8, seconds: 0.5)
        try await Self.waitUntil("eight buffers") { sink.scheduledSamples.count == 8 }

        sink.drainFirst(2)   // one second played
        await session.cancel()

        try await Self.waitUntil("the cut report") { reports.all.count == 1 }
        let report = try #require(reports.all.first)
        #expect(report.outcome == .cut)
        #expect(report.isEstimated, "every Bicycle report is a time estimate")
        #expect(report.framesPlayed > 0, "played audio must be reported, got \(report.framesPlayed)")
        #expect(report.framesGenerated >= report.framesPlayed)
        // 1.0 s × 11 chars/s = 11 chars, "The quick b", cut back to a word.
        #expect(report.heard == HeardEstimate(playedSeconds: 1.0, text: "The quick"),
                "got \(String(describing: report.heard))")
    }

    @Test("a reply cut under 0.3 s of played audio reports nothing heard")
    func cutUnderAThirdOfASecondHeardNothing() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        let text = "The quick brown fox jumps over the lazy dog."
        await session.enqueue(SpeechChunk(text: text, isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: text)) { reports.add($0) }
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 20, seconds: 0.1)
        try await Self.waitUntil("twenty buffers") { sink.scheduledSamples.count == 20 }

        sink.drainFirst(2)   // 0.2 s played
        await session.cancel()

        try await Self.waitUntil("the cut report") { reports.all.count == 1 }
        let heard = try #require(reports.all.first?.heard)
        #expect(abs(heard.playedSeconds - 0.2) < 0.001)
        #expect(heard.text.isEmpty)
    }

    @Test("a late reply.done for a cancelled reply does not end or cut the next reply")
    func lateDoneForCancelledReplyIsIgnored() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let finished = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "First.", isMidSentence: false))
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 1, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 1 }
        await session.cancel()

        #expect(await session.beginReply(voice: "diana", onStart: {}))
        await session.enqueue(SpeechChunk(text: "Second.", isMidSentence: false),
                              tag: UtteranceTag(id: 2, owner: nil, text: "Second.")) { reports.add($0) }
        await session.finish(onPlaybackFinished: { finished.bump() })
        socket.pushResponseStarted(reply: 2)
        // Reply 1's done, 6–8 s late, as the server sends it.
        socket.pushReplyDone(reply: 1)
        Self.pushAudio(socket, buffers: 1, seconds: 0.5)
        try await Self.waitUntil("reply 2 audio") { sink.scheduledSamples.count == 2 }
        try await Task.sleep(for: .milliseconds(40))
        #expect(reports.all.isEmpty, "reply 2 must still be open, got \(reports.all)")

        sink.drain()
        socket.pushReplyDone(reply: 2)
        try await Self.waitUntil("reply 2 to finish") { finished.value == 1 }
        #expect(reports.all.map(\.outcome) == [.complete])
    }

    @Test("a reply whose audio all played is reported complete when the next reply starts before its reply.done")
    func drainedReplyIsCompleteWhenNextBeginsBeforeDone() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink, quietWindow: .zero)
        let reports = Reports()
        let finished = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Short phrase.", isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: "Short phrase.")) { reports.add($0) }
        await session.finish(onPlaybackFinished: { finished.bump() })
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 3, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 3 }
        sink.drain()   // every sample played; reply.done is still 6 s away

        #expect(await session.beginReply(voice: "diana", onStart: {}))

        try await Self.waitUntil("reply 1's report") { reports.all.count == 1 }
        #expect(reports.all.first?.outcome == .complete,
                "a reply the person heard to its end was not cut, got \(reports.all)")
        #expect(reports.all.first?.isEstimated == true,
                "a played-out Bicycle report is still a time estimate")
        #expect(finished.value == 1)
    }

    @Test("a walk caption after a reply that played to its end opens at once, without stopping the speaker")
    func replyAfterAPlayedOutReplyDoesNotStopTheSpeaker() async throws {
        // The setup line ("... Watch how that computer gathers ...") played out and its reply.done closed it.
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let finished = Counter()
        let socket = try await Self.beginFirstReply(session, opener)
        await session.enqueue(SpeechChunk(text: "Watch how it works.", isMidSentence: false))
        await session.finish(onPlaybackFinished: { finished.bump() })
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 2, seconds: 0.5)
        try await Self.waitUntil("reply 1 audio") { sink.scheduledSamples.count == 2 }
        sink.drain()
        socket.pushReplyDone(reply: 1)
        try await Self.waitUntil("reply 1 to end") { finished.value == 1 }
        sink.stopDelay = 2
        let stopsBefore = sink.stopCount

        let began = ContinuousClock.now
        #expect(await session.beginReply(voice: "diana", kind: .announcement, onStart: {}))
        let opened = began.duration(to: .now)

        #expect(opened < .milliseconds(300), "the caption's reply took \(opened) to open")
        #expect(sink.stopCount == stopsBefore, "nothing was playing, so nothing needed stopping")
        #expect(socket.sentMessages.last == #"{"type":"reply.start","reply":2}"#)
    }

    // MARK: Stop fast

    @Test("silenceNow stops the speaker at once, freezes played time, and drops frames until cancel")
    func silenceNowStopsAndFreezesPlayedTime() async throws {
        let opener = FakeOpener()
        let sink = FakeSink()
        let session = BicycleCloudSpeechSession(opener: opener, sink: sink)
        let reports = Reports()
        let socket = try await Self.beginFirstReply(session, opener)
        let text = "The quick brown fox jumps over the lazy dog."
        await session.enqueue(SpeechChunk(text: text, isMidSentence: false),
                              tag: UtteranceTag(id: 1, owner: nil, text: text)) { reports.add($0) }
        socket.pushResponseStarted(reply: 1)
        Self.pushAudio(socket, buffers: 8, seconds: 0.5)
        try await Self.waitUntil("eight buffers") { sink.scheduledSamples.count == 8 }
        sink.drainFirst(2)
        let stopsBefore = sink.stopCount

        session.silenceNow()

        #expect(sink.stopCount == stopsBefore + 1, "the speaker stops before anything is awaited")
        // AVAudioPlayerNode.stop reports the dropped buffers as played.
        sink.drain()
        // A frame the server already had in flight.
        Self.pushAudio(socket, buffers: 1, seconds: 0.5)
        try await Task.sleep(for: .milliseconds(40))
        #expect(sink.scheduledSamples.count == 8, "nothing is scheduled after the silence")

        await session.cancel()
        #expect(socket.sentMessages.contains(#"{"type":"response.cancel","reply":1}"#))
        try await Self.waitUntil("the cut report") { reports.all.count == 1 }
        #expect(reports.all.first?.heard?.playedSeconds == 1.0,
                "only what played before the silence was heard, got \(String(describing: reports.all.first?.heard))")
    }

    // MARK: Small thread-safe boxes for the assertions above

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    final class Reports: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [UtterancePlayback] = []
        func add(_ report: UtterancePlayback) { lock.lock(); items.append(report); lock.unlock() }
        var all: [UtterancePlayback] { lock.lock(); defer { lock.unlock() }; return items }
    }
}
