import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Perceive

/// The Bicycle Cloud recogniser (`saral.asr.v1`, Deepgram Flux behind Bicycle), without a server.
struct BicycleCloudStreamingASRTests {

    // MARK: Doubles

    final class FakeSocket: BicycleTranscriptionSocket, @unchecked Sendable {
        struct Closed: Error {}

        private let lock = NSLock()
        private var texts: [String] = []
        private var binaries: [Data] = []
        private var inbox: [BicycleSocketMessage] = []
        private var waiter: CheckedContinuation<BicycleSocketMessage, Error>?
        private var closed = false

        var sentText: [String] {
            lock.lock(); defer { lock.unlock() }
            return texts
        }

        var sentBinary: [Data] {
            lock.lock(); defer { lock.unlock() }
            return binaries
        }

        var wasClosed: Bool {
            lock.lock(); defer { lock.unlock() }
            return closed
        }

        func send(text: String) async throws {
            guard record(text: text) else { throw Closed() }
        }

        func send(binary: Data) async throws {
            guard record(binary: binary) else { throw Closed() }
        }

        private func record(text: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return false }
            texts.append(text)
            return true
        }

        private func record(binary: Data) -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return false }
            binaries.append(binary)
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
            let pending = waiter
            waiter = nil
            lock.unlock()
            pending?.resume(throwing: Closed())
        }

        func push(_ json: String) {
            lock.lock()
            let pending = waiter
            waiter = nil
            if pending == nil { inbox.append(.text(json)) }
            lock.unlock()
            pending?.resume(returning: .text(json))
        }

        func pushHandshake() {
            push(#"{"type":"session.created"}"#)
            push(#"{"type":"session.configured","model":"flux-general-en","sample_rate":16000}"#)
        }

        func pushTranscript(turn: Int, event: String, text: String, audioEnd: Double? = nil) {
            let end = audioEnd.map { ",\"audio_end_s\":\($0)" } ?? ""
            push(#"{"type":"transcript","turn":\#(turn),"event":"\#(event)","text":"\#(text)"\#(end)}"#)
        }
    }

    final class FakeOpener: BicycleTranscriptionSocketOpening, @unchecked Sendable {
        private let lock = NSLock()
        private var sockets: [FakeSocket] = []
        private let autoHandshake: Bool
        private let limit: Int

        init(autoHandshake: Bool = true, limit: Int = .max) {
            self.autoHandshake = autoHandshake
            self.limit = limit
        }

        var opened: [FakeSocket] {
            lock.lock(); defer { lock.unlock() }
            return sockets
        }

        func openTranscriptionSocket() -> (any BicycleTranscriptionSocket)? {
            lock.lock()
            guard sockets.count < limit else { lock.unlock(); return nil }
            let socket = FakeSocket()
            sockets.append(socket)
            lock.unlock()
            if autoHandshake { socket.pushHandshake() }
            return socket
        }
    }

    // MARK: Helpers

    static func json(_ text: String) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:]
    }

    static func second(of value: Float = 0.1) -> CapturedAudio {
        CapturedAudio(samples: Array(repeating: value, count: 16_000), sampleRate: 16_000)
    }

    /// Polls until `condition` holds or two seconds pass.
    static func eventually(_ condition: @escaping () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return await condition()
    }

    static func connected(
        keyterms: [String]? = nil, confirmBudget: Duration = .milliseconds(300)
    ) async throws -> (BicycleCloudStreamingASR, FakeOpener, FakeSocket) {
        let opener = FakeOpener()
        let asr = BicycleCloudStreamingASR(
            opener: opener, keyterms: keyterms, confirmBudget: confirmBudget, trace: { _ in })
        try await asr.prepare()
        return (asr, opener, opener.opened[0])
    }

    // MARK: Handshake

    @Test("prepare opens the socket, sends session.start with the wire fields, and waits for session.configured")
    func handshakeSendsSessionStart() async throws {
        let (_, opener, socket) = try await Self.connected(keyterms: ["Claude", "Codex"])
        #expect(opener.opened.count == 1)
        let start = Self.json(try #require(socket.sentText.first))
        #expect(start["type"] as? String == "session.start")
        #expect(start["encoding"] as? String == "linear16")
        #expect((start["sample_rate"] as? NSNumber)?.intValue == 16_000)
        #expect(start["keyterms"] as? [String] == ["Claude", "Codex"])
    }

    @Test("VOI-220: Flux's session-start keyterms are the filtered list, user keywords first")
    func sessionStartCarriesUserKeywords() async throws {
        let terms = VoiceTranscriptionVocabulary.recognitionTerms(
            userKeywords: ["Zorblax"], projectTerms: ["UploadRetry"])
        let (_, _, socket) = try await Self.connected(
            keyterms: RecogniserSpec.bicycleCloud.recognitionVocabulary(terms))
        let start = Self.json(try #require(socket.sentText.first))
        let sent = try #require(start["keyterms"] as? [String])
        #expect(sent.first == "Zorblax")
        #expect(sent.contains("Codex"))
        #expect(sent.contains("UploadRetry"))
        #expect(sent.contains("Pi"), "421265bf: Pi is a harness name, kept like Codex")
        #expect(!sent.contains("low"))
    }

    @Test("with no keyterms, session.start omits the field")
    func sessionStartOmitsEmptyKeyterms() async throws {
        let (_, _, socket) = try await Self.connected(keyterms: nil)
        let start = Self.json(try #require(socket.sentText.first))
        #expect(start["keyterms"] == nil)
    }

    @Test("an error event during the handshake makes prepare throw with the server's message")
    func errorEventFailsPrepare() async throws {
        let opener = FakeOpener(autoHandshake: false)
        let asr = BicycleCloudStreamingASR(opener: opener, trace: { _ in })
        let preparing = Task { try await asr.prepare() }
        #expect(await Self.eventually { opener.opened.count == 1 })
        let socket = opener.opened[0]
        socket.push(#"{"type":"session.created"}"#)
        socket.push(#"{"type":"error","message":"Saral cloud transcription unavailable"}"#)
        do {
            try await preparing.value
            Issue.record("prepare did not throw")
        } catch {
            #expect(error.localizedDescription.contains("Saral cloud transcription unavailable"))
        }
        #expect(socket.wasClosed)
    }

    @Test("a handshake that never configures fails within the budget")
    func silentHandshakeTimesOut() async throws {
        let opener = FakeOpener(autoHandshake: false)
        let asr = BicycleCloudStreamingASR(
            opener: opener, handshakeBudget: .milliseconds(200), trace: { _ in })
        let started = ContinuousClock.now
        await #expect(throws: (any Error).self) { try await asr.prepare() }
        #expect(ContinuousClock.now - started < .seconds(2))
    }

    @Test("no endpoint configured makes prepare throw")
    func noEndpointFailsPrepare() async throws {
        let asr = BicycleCloudStreamingASR(opener: FakeOpener(limit: 0), trace: { _ in })
        await #expect(throws: (any Error).self) { try await asr.prepare() }
    }

    @Test("the transcription endpoint is Bicycle's base URL as a websocket")
    func endpointFromBaseURL() {
        #expect(BicycleCloudStreamingASR.endpoint(baseURL: "https://saral.example.com/")?.absoluteString
            == "wss://saral.example.com/v1/audio/transcription/ws")
        #expect(BicycleCloudStreamingASR.endpoint(baseURL: "http://localhost:8080")?.absoluteString
            == "ws://localhost:8080/v1/audio/transcription/ws")
    }

    // MARK: Audio

    @Test("audio goes out as 16 kHz little-endian signed 16-bit PCM")
    func audioIsConvertedToLinear16() async throws {
        let (asr, _, socket) = try await Self.connected()
        try await asr.append(CapturedAudio(samples: [0, 1, -1, 0.5, 2], sampleRate: 16_000))
        let bytes = [UInt8](try #require(socket.sentBinary.first))
        #expect(bytes == [0x00, 0x00, 0xFF, 0x7F, 0x01, 0x80, 0x00, 0x40, 0xFF, 0x7F])
    }

    @Test("audio at another rate is resampled to 16 kHz")
    func audioIsResampled() async throws {
        let (asr, _, socket) = try await Self.connected()
        try await asr.append(CapturedAudio(samples: Array(repeating: 0.25, count: 4_800), sampleRate: 48_000))
        #expect(socket.sentBinary.first?.count == 1_600 * 2)
    }

    @Test("a dead socket is replaced once on append; a second failure throws")
    func appendReconnectsOnce() async throws {
        let opener = FakeOpener(limit: 2)
        let asr = BicycleCloudStreamingASR(opener: opener, trace: { _ in })
        try await asr.prepare()
        opener.opened[0].close(normally: false)
        try await asr.append(Self.second())
        #expect(opener.opened.count == 2)
        #expect(opener.opened[1].sentBinary.count == 1)

        opener.opened[1].close(normally: false)
        await #expect(throws: (any Error).self) { try await asr.append(Self.second()) }
    }

    // MARK: Transcripts

    @Test("the volatile transcript joins ended Flux turns with the open turn's latest text")
    func volatileAcrossFluxTurns() async throws {
        let (asr, _, socket) = try await Self.connected()
        socket.pushTranscript(turn: 0, event: "StartOfTurn", text: "")
        socket.pushTranscript(turn: 0, event: "Update", text: "hello")
        #expect(await Self.eventually { await asr.volatileTranscript() == "hello" })
        socket.pushTranscript(turn: 0, event: "EndOfTurn", text: "hello there")
        socket.pushTranscript(turn: 1, event: "StartOfTurn", text: "")
        socket.pushTranscript(turn: 1, event: "Update", text: "how are")
        #expect(await Self.eventually { await asr.volatileTranscript() == "hello there how are" })
        socket.pushTranscript(turn: 1, event: "EagerEndOfTurn", text: "how are you")
        #expect(await Self.eventually { await asr.volatileTranscript() == "hello there how are you" })
    }

    @Test("confirm waits for a transcript that covers the audio sent, then clears")
    func confirmWaitsForCoverage() async throws {
        let (asr, _, socket) = try await Self.connected()
        try await asr.append(Self.second())
        socket.pushTranscript(turn: 0, event: "Update", text: "open the", audioEnd: 0.5)
        #expect(await Self.eventually { await asr.volatileTranscript() == "open the" })

        let started = ContinuousClock.now
        let confirming = Task { try await asr.confirmTranscript() }
        try await Task.sleep(for: .milliseconds(60))
        socket.pushTranscript(turn: 0, event: "Update", text: "open the door", audioEnd: 1.0)
        let confirmed = try await confirming.value
        #expect(confirmed == "open the door")
        #expect(ContinuousClock.now - started < .milliseconds(290))
        #expect(await asr.volatileTranscript() == "")
    }

    @Test("confirm gives up at its bound and returns what it has")
    func confirmTimesOutAtBound() async throws {
        let (asr, _, socket) = try await Self.connected(confirmBudget: .milliseconds(300))
        try await asr.append(Self.second())
        socket.pushTranscript(turn: 0, event: "Update", text: "partial words", audioEnd: 0.2)
        #expect(await Self.eventually { await asr.volatileTranscript() == "partial words" })

        let started = ContinuousClock.now
        let confirmed = try await asr.confirmTranscript()
        let waited = ContinuousClock.now - started
        #expect(confirmed == "partial words")
        #expect(waited >= .milliseconds(280))
        #expect(waited < .seconds(1))
    }

    @Test("a confirmed Flux turn's later text contributes only the words after what was confirmed")
    func lateTextAfterConfirmIsNotRepeated() async throws {
        let (asr, _, socket) = try await Self.connected()
        try await asr.append(Self.second())
        socket.pushTranscript(turn: 0, event: "Update", text: "hello", audioEnd: 1.0)
        #expect(await Self.eventually { await asr.volatileTranscript() == "hello" })
        #expect(try await asr.confirmTranscript() == "hello")

        socket.pushTranscript(turn: 0, event: "EndOfTurn", text: "hello world", audioEnd: 1.4)
        #expect(await Self.eventually { await asr.volatileTranscript() == "world" })
    }

    @Test("reset drops the open Flux turn, including text that arrives for it afterwards")
    func resetDropsOpenTurn() async throws {
        let (asr, _, socket) = try await Self.connected()
        socket.pushTranscript(turn: 0, event: "Update", text: "cut words")
        #expect(await Self.eventually { await asr.volatileTranscript() == "cut words" })
        await asr.reset()
        #expect(await asr.volatileTranscript() == "")

        socket.pushTranscript(turn: 0, event: "EndOfTurn", text: "cut words and more")
        socket.pushTranscript(turn: 1, event: "Update", text: "new turn")
        #expect(await Self.eventually { await asr.volatileTranscript() == "new turn" })
    }

    // MARK:: turn.finalize

    final class TraceLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func add(_ line: String) { lock.lock(); lines.append(line); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }

    static func connectedTracing() async throws
        -> (BicycleCloudStreamingASR, FakeSocket, TraceLines) {
        let opener = FakeOpener()
        let lines = TraceLines()
        let asr = BicycleCloudStreamingASR(opener: opener, trace: { lines.add($0) })
        try await asr.prepare()
        return (asr, opener.opened[0], lines)
    }

    @Test("VOI-244: finalizing a turn sends turn.finalize once, in session.end's envelope")
    func finalizeIsSentOnce() async throws {
        let (asr, socket, lines) = try await Self.connectedTracing()
        let op = UUID()
        #expect(await asr.finalizeTurn(operationID: op))
        #expect(await asr.finalizeTurn(operationID: op))
        let finalizes = socket.sentText.filter { Self.json($0)["type"] as? String == "turn.finalize" }
        #expect(finalizes == [#"{"type":"turn.finalize"}"#])
        #expect(lines.all.contains("asr finalize sent op=\(op.uuidString)"))
    }

    @Test("VOI-244: no final within 300 ms of turn.finalize → the partial is the turn")
    func missingFinalFallsBackToPartial() async throws {
        let (asr, socket, lines) = try await Self.connectedTracing()
        try await asr.append(Self.second())
        socket.pushTranscript(turn: 0, event: "Update", text: "ten thousand feet overview")
        #expect(await Self.eventually { await asr.volatileTranscript() == "ten thousand feet overview" })

        let started = ContinuousClock.now
        #expect(await asr.finalizeTurn(operationID: UUID()))
        let confirmed = try await asr.confirmTranscript()
        let waited = ContinuousClock.now - started
        #expect(confirmed == "ten thousand feet overview")
        #expect(waited >= .milliseconds(280))
        #expect(waited < .seconds(1))
        // fd83b7c3: the trace line is now `asr final … source=provisional_timeout`.
        #expect(lines.all.contains { $0.hasPrefix("asr final ") && $0.contains("source=provisional_timeout") })
    }

    @Test("VOI-244: a final arriving after turn.finalize is the turn, without waiting out the bound")
    func finalAfterFinalizeIsUsed() async throws {
        let (asr, socket, lines) = try await Self.connectedTracing()
        try await asr.append(Self.second())
        socket.pushTranscript(turn: 0, event: "Update", text: "overview of the")
        #expect(await Self.eventually { await asr.volatileTranscript() == "overview of the" })

        let started = ContinuousClock.now
        #expect(await asr.finalizeTurn(operationID: UUID()))
        let confirming = Task { try await asr.confirmTranscript() }
        try await Task.sleep(for: .milliseconds(60))
        socket.pushTranscript(turn: 0, event: "EndOfTurn", text: "overview of the system.")
        let confirmed = try await confirming.value
        #expect(confirmed == "overview of the system.")
        #expect(ContinuousClock.now - started < .milliseconds(250))
        #expect(!lines.all.contains { $0.hasPrefix("asr final missing") })
    }

    @Test("VOI-244: an empty StartOfTurn mid-turn does not blank the partial")
    func emptyStartOfTurnKeepsPartial() async throws {
        let (asr, _, socket) = try await Self.connected()
        socket.pushTranscript(turn: 0, event: "Update", text: "help me get some")
        #expect(await Self.eventually { await asr.volatileTranscript() == "help me get some" })
        socket.pushTranscript(turn: 0, event: "StartOfTurn", text: "")
        socket.pushTranscript(turn: 5, event: "Update", text: "marker")
        #expect(await Self.eventually { await asr.volatileTranscript().hasSuffix("marker") })
        #expect(await asr.volatileTranscript() == "help me get some marker")
    }

    @Test("close sends session.end and closes the socket")
    func closeSendsSessionEnd() async throws {
        let (asr, _, socket) = try await Self.connected()
        socket.push(#"{"type":"session.done"}"#)
        await asr.close()
        #expect(socket.sentText.contains { Self.json($0)["type"] as? String == "session.end" })
        #expect(socket.wasClosed)
    }

    // MARK: -: the final words wait counts from the end of speech

    static func connectedWaiting(finalSilence: Duration = .milliseconds(500)) async throws
        -> (BicycleCloudStreamingASR, FakeSocket, TraceLines) {
        let opener = FakeOpener()
        let lines = TraceLines()
        let asr = BicycleCloudStreamingASR(opener: opener, finalSilence: finalSilence, trace: { lines.add($0) })
        try await asr.prepare()
        try await asr.append(Self.second())
        opener.opened[0].pushTranscript(turn: 0, event: "Update", text: "how does paste work")
        #expect(await Self.eventually { await asr.volatileTranscript() == "how does paste work" })
        return (asr, opener.opened[0], lines)
    }

    static func waitedForFinal(_ asr: BicycleCloudStreamingASR, silence: TimeInterval) async throws
        -> (String, Duration) {
        let started = ContinuousClock.now
        #expect(await asr.finalizeTurn(operationID: UUID(), silence: silence))
        let confirmed = try await asr.confirmTranscript()
        return (confirmed, ContinuousClock.now - started)
    }

    @Test("VOI-248: 0.2 s of silence at the turn end and 500 ms in all: the partial is the turn after 300 ms more")
    func shortSilenceWaitsTheRest() async throws {
        let (asr, _, lines) = try await Self.connectedWaiting()
        let (confirmed, waited) = try await Self.waitedForFinal(asr, silence: 0.2)
        #expect(confirmed == "how does paste work")
        #expect(waited >= .milliseconds(280), "waited \(waited)")
        #expect(waited < .milliseconds(450), "waited \(waited)")
        #expect(lines.all.contains { $0.hasPrefix("asr final missing") })
    }

    @Test("VOI-248: 0.4 s of silence at the turn end: about 100 ms more")
    func longerSilenceWaitsLess() async throws {
        let (asr, _, _) = try await Self.connectedWaiting()
        let (_, waited) = try await Self.waitedForFinal(asr, silence: 0.4)
        #expect(waited >= .milliseconds(80), "waited \(waited)")
        #expect(waited < .milliseconds(250), "waited \(waited)")
    }

    @Test("VOI-248: 0.61 s of silence already past the 500 ms total: no wait, the partial is the turn")
    func silencePastTheTotalDoesNotWait() async throws {
        let (asr, _, _) = try await Self.connectedWaiting()
        let (confirmed, waited) = try await Self.waitedForFinal(asr, silence: 0.61)
        #expect(confirmed == "how does paste work")
        #expect(waited < .milliseconds(100), "waited \(waited)")
    }

    @Test("VOI-248: the total comes from CANVAS_ASR_FINAL_SILENCE_MS, process first, then .env, default 500")
    func totalSilenceIsReadFromTheEnvironment() {
        #expect(ASRFinalSilence.variable == "CANVAS_ASR_FINAL_SILENCE_MS")
        #expect(ASRFinalSilence.milliseconds(environment: [:], dotEnv: [:]) == 500)
        #expect(ASRFinalSilence.milliseconds(environment: [:], dotEnv: ["CANVAS_ASR_FINAL_SILENCE_MS": "700"]) == 700)
        #expect(ASRFinalSilence.milliseconds(environment: ["CANVAS_ASR_FINAL_SILENCE_MS": " 800 "],
                                             dotEnv: ["CANVAS_ASR_FINAL_SILENCE_MS": "700"]) == 800)
        #expect(ASRFinalSilence.milliseconds(environment: ["CANVAS_ASR_FINAL_SILENCE_MS": "soon"], dotEnv: [:]) == 500)
        #expect(ASRFinalSilence.milliseconds(environment: ["CANVAS_ASR_FINAL_SILENCE_MS": "-5"], dotEnv: [:]) == 500)
    }
}
