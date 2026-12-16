import Foundation
import Base
import RuntimeCore

// MARK: - The wire

/// The audio format announced in `response.started`. Read, not assumed: a hard-coded format mis-renders silently if the server changes.
public struct BicycleAudioFormat: Sendable, Equatable {
    public var encoding: String
    public var sampleRate: Double
    public var channels: Int

    public init(encoding: String, sampleRate: Double, channels: Int) {
        self.encoding = encoding
        self.sampleRate = sampleRate
        self.channels = channels
    }

    public static let expected = BicycleAudioFormat(
        encoding: "pcm_s16le", sampleRate: 24_000, channels: 1)
}

/// A protocol so the session's sequencing and cancel logic can be tested without a Nari server.
public protocol BicycleSpeechSocket: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> BicycleSocketMessage
    func close(normally: Bool)
}

/// `nil` when no endpoint is configured: Bicycle is unreachable and the system voice answers instead.
public protocol BicycleSpeechSocketOpening: Sendable {
    func openSocket() -> (any BicycleSpeechSocket)?
}

/// `onPlayed` must fire when the device has finished the samples, not when it accepted them; barge-in timing depends on it.
public protocol BicycleAudioSink: AnyObject, Sendable {
    func prepare(format: BicycleAudioFormat) throws
    func schedule(samples: [Float], onPlayed: @escaping @Sendable () -> Void)
    func startIfNeeded()
    func stop()
}

/// Rendered by hand, not `Codable`, so the wire bytes are explicit and stable.
public enum BicycleSpeechClientEvent: Sendable, Equatable {
    /// `board` and `reasoningContext` are left off the wire when nil.
    case sessionStart(voice: String, board: String? = nil, reasoningContext: String? = nil)
    case sessionVoice(voice: String)
    case replyStart(reply: Int)
    case appendText(reply: Int, sequence: Int, text: String)
    case endInput(reply: Int, sequence: Int)
    case cancel(reply: Int)
    /// Starts the LLM for this reply on the server; nothing is spoken until `release`. `request` and `filters` are JSON objects.
    case generate(reply: Int, request: Data, filters: Data, traceparent: String? = nil)
    case release(reply: Int)

    public var json: String {
        switch self {
        case let .sessionStart(voice, board, reasoningContext):
            let boardJSON = board.map { #","board":\#(Self.quoted($0))"# } ?? ""
            let contextJSON = reasoningContext.map { #","reasoning_context":\#(Self.quoted($0))"# } ?? ""
            return #"{"type":"session.start","voice":\#(Self.quoted(voice))\#(boardJSON)\#(contextJSON)}"#
        case let .sessionVoice(voice):
            return #"{"type":"session.voice","voice":\#(Self.quoted(voice))}"#
        case let .replyStart(reply):
            return #"{"type":"reply.start","reply":\#(reply)}"#
        case let .appendText(reply, sequence, text):
            return #"{"type":"input_text.append","reply":\#(reply),"sequence":\#(sequence),"text":\#(Self.quoted(text))}"#
        case let .endInput(reply, sequence):
            return #"{"type":"input_text.end","reply":\#(reply),"sequence":\#(sequence)}"#
        case let .cancel(reply):
            return #"{"type":"response.cancel","reply":\#(reply)}"#
        case let .generate(reply, request, filters, traceparent):
            let requestJSON = String(decoding: request, as: UTF8.self)
            let filtersJSON = String(decoding: filters, as: UTF8.self)
            let trace = traceparent.map { #","traceparent":\#(Self.quoted($0))"# } ?? ""
            return #"{"type":"reply.generate","reply":\#(reply),"request":\#(requestJSON),"filters":\#(filtersJSON),"hold":true\#(trace)}"#
        case let .release(reply):
            return #"{"type":"reply.release","reply":\#(reply)}"#
        }
    }

    static func isJSONObject(_ data: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: data)) is [String: Any]
    }

    /// Escapes through `JSONSerialization`: chunk text is model output and contains quotes.
    static func quoted(_ string: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [string]),
              let array = String(data: data, encoding: .utf8)
        else { return "\"\"" }
        return String(array.dropFirst().dropLast())
    }
}

/// Only `error` is a failure; the session socket survives all four.
public enum BicycleReplyEndReason: Sendable, Equatable {
    case stop
    case cancelled
    case silence
    case error
    case toolCall
}

public struct BicycleChainFailure: Error, LocalizedError, Equatable {
    public let reply: Int
    public let message: String
    public var errorDescription: String? { "Bicycle Cloud could not generate reply \(reply): \(message)" }
}

public let bicycleReplyGenerateFeature = "reply.generate"

public enum BicycleSpeechServerEvent: Sendable, Equatable {
    case sessionCreated(features: [String])
    case llmLine(reply: Int, line: String)
    case sequenceText(reply: Int, sequence: Int, text: String)
    case sessionConfigured(voice: String)
    /// Canvas keeps the board's reasoning context and sends it back in the next `session.start`.
    case reasoningContext(board: String, context: String)
    case responseStarted(reply: Int, format: BicycleAudioFormat, exactStarts: Bool,
                         audioComplete: Bool = false)
    /// Comes before `reply.done`.
    case replyAudioComplete(reply: Int)
    /// `audioOffsetSamples` is per channel.
    case sequenceStarted(reply: Int, sequence: Int, audioOffsetSamples: Int)
    case replyDone(reply: Int, reason: BicycleReplyEndReason, message: String?)
    /// The server closes the socket after it.
    case failure(String)
    /// Ignored, not an error: the server may add events.
    case other(String)

    public static func decode(_ text: String) -> BicycleSpeechServerEvent {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else { return .other(text) }

        let reply = (object["reply"] as? NSNumber)?.intValue ?? 0
        switch type {
        case "session.created":
            return .sessionCreated(features: object["features"] as? [String] ?? [])
        case "llm.line":
            return .llmLine(reply: reply, line: object["line"] as? String ?? "")
        case "sequence.text":
            return .sequenceText(reply: reply,
                                 sequence: (object["sequence"] as? NSNumber)?.intValue ?? 0,
                                 text: object["text"] as? String ?? "")
        case "session.configured":
            return .sessionConfigured(voice: object["voice"] as? String ?? "")
        case "session.reasoning_context":
            return .reasoningContext(board: object["board"] as? String ?? "",
                                     context: object["reasoning_context"] as? String ?? "")
        case "response.started":
            let audio = object["audio"] as? [String: Any] ?? [:]
            return .responseStarted(reply: reply, format: BicycleAudioFormat(
                encoding: audio["encoding"] as? String ?? BicycleAudioFormat.expected.encoding,
                sampleRate: (audio["sample_rate"] as? NSNumber)?.doubleValue
                    ?? BicycleAudioFormat.expected.sampleRate,
                channels: (audio["channels"] as? NSNumber)?.intValue
                    ?? BicycleAudioFormat.expected.channels),
                exactStarts: object["sequence_starts"] as? String == "exact",
                audioComplete: (object["audio_complete"] as? Bool) == true)
        case "reply.audio_complete":
            return .replyAudioComplete(reply: reply)
        case "sequence.started":
            return .sequenceStarted(
                reply: reply,
                sequence: (object["sequence"] as? NSNumber)?.intValue ?? 0,
                audioOffsetSamples: (object["audio_offset_samples"] as? NSNumber)?.intValue ?? 0)
        case "reply.done":
            // An unknown reason reads as `stop`: inventing a failure would wake the system voice for a reply already heard.
            let reason: BicycleReplyEndReason
            switch object["reason"] as? String {
            case "error": reason = .error
            case "cancelled": reason = .cancelled
            case "silence": reason = .silence
            case "tool_call": reason = .toolCall
            default: reason = .stop
            }
            var message = object["message"] as? String
            if let stage = object["stage"] as? String, let text = message { message = "\(stage): \(text)" }
            return .replyDone(reply: reply, reason: reason, message: message)
        case "error":
            return .failure(object["message"] as? String ?? "Bicycle Cloud reported an error")
        default:
            return .other(text)
        }
    }
}

/// A per-board reasoning context (scene, mood, tone) is kept and sent in `session.start`.
public enum BicycleReasoningContextStore {
    static let prefix = "bicycle.reasoningContext."

    public static func context(for board: String, defaults: UserDefaults = .standard) -> String? {
        let stored = defaults.string(forKey: prefix + board)
        return stored?.isEmpty == false ? stored : nil
    }

    public static func save(_ context: String, for board: String, defaults: UserDefaults = .standard) {
        defaults.set(context, forKey: prefix + board)
    }
}

// MARK: - The session

/// One socket per mic session, carrying every reply; opening at mic click keeps the handshake off
/// the reply path. Late frames after cancel are dropped by generation, which keeps barge-in silent.
public final class BicycleCloudSpeechSession: @unchecked Sendable {

    enum Outcome: Sendable, Equatable {
        case finished
        /// `afterAudio`: before any sound the system voice takes over; after it the reply must not restart.
        case failed(afterAudio: Bool)
        case cancelled
    }

    /// Every later `beginReply` joins the connect in flight, so an unbounded handshake would be unbounded silence.
    static let handshakeBudget: TimeInterval = 5

    private let opener: any BicycleSpeechSocketOpening
    private let sink: any BicycleAudioSink
    private let lock = NSLock()

    private var socket: (any BicycleSpeechSocket)?
    private var receiveTask: Task<Void, Never>?
    /// Bumped when the socket is replaced or dies, so an old receive loop cannot touch its successor's reply.
    private var socketEpoch = 0
    private var connectTask: Task<Bool, Never>?
    /// Bumped by `disconnect()` so a connect in flight discards its socket.
    private var connectEpoch = 0
    /// The voice last requested, not the echo: the echo of an unknown id is the default and would resend every reply.
    private var requestedVoice: String?
    private var nextReply = 1
    private var board: String?

    /// Bumped by every cancel and new reply; anything carrying an older number is dropped.
    private var generation = 0
    private var replyNumber: Int?
    private var replyStartAt: ContinuousClock.Instant?
    private var sequence = 0
    /// Rule 6: binary frames count only after this reply's `response.started` and until it ends.
    private var audioAllowed = false
    /// Carries an odd trailing byte to the next frame; dropping it shifts every later sample. Per reply.
    private var carry = Data()
    private var format = BicycleAudioFormat.expected
    private var preparedFormat: BicycleAudioFormat?
    private var didStartPlayback = false
    private var onStart: (@Sendable () -> Void)?
    private var onPlaybackFinished: (@Sendable () -> Void)?
    /// Fires once when input is closed and all scheduled audio played, 6–8 s before `reply.done`.
    private var onDrained: (@Sendable () -> Void)?
    private var inputFinished = false
    private var replyFinished = false
    private var audioCompleteAnnounced = false
    private var audioCompleteReceived = false
    /// Whether the last drain was certain. Kept past clearing: the queue reads it after a hop.
    private var drainCertain = true
    /// Without `reply.audio_complete`, a reply is drained only after `quietWindow` with no frame; an empty device mid-gap is not the end.
    private var lastAudioAt: ContinuousClock.Instant?
    private let quietWindow: Duration
    private var scheduled = 0
    private var reports: [PendingReport] = []
    private var sentTexts: [String] = []
    /// Scheduled vs played samples are the only clock: Nari sends no word timestamps.
    private var scheduledSamples = 0
    private var playedSamples = 0
    /// Set by `silenceNow()` until `cancel()` arrives.
    private var silenced = false

    // A text's start is the server's exact offset (`sequence.started`) or an estimate from played time.

    private var exactStarts = false
    /// Per channel.
    private var sequenceOffsets: [Int: Int] = [:]
    private var textStarts: [Int] = []
    private var joinedCount = 0
    private var estimatedBegun = 0
    private var joinedLast: Character?
    private var pendingStarts: [(textIndex: Int, callback: @Sendable () -> Void)] = []

    // Server-generated replies: LLM lines come back as `llm.line`, spoken text as `sequence.text`; the first chunk sends `reply.release`.

    private var features: Set<String> = []
    private struct ChainPart {
        let epoch: Int
        let lines: AsyncThrowingStream<String, Error>.Continuation
        var llmEnded = false
        var texts: [String] = []
        var adopted = false
    }
    private var chainParts: [Int: ChainPart] = [:]
    private var pendingChain: Int?
    private var chainMode = false
    private var released = false
    private var localTexts: [String] = []
    private var chainEnded = false
    /// Nonzero only when a generated reply continues as a fed one (`continueFedLocked`).
    private var sequenceBase = 0
    private var audioBase = 0

    private struct PendingReport {
        let tag: UtteranceTag
        let callback: @Sendable (UtterancePlayback) -> Void
        let textIndex: Int
    }

    private typealias Delivery = (callback: @Sendable (UtterancePlayback) -> Void,
                                  playback: UtterancePlayback)
    private var oneShotOutcome: Outcome?
    private var oneShotWaiter: CheckedContinuation<Outcome, Never>?

    /// `quietWindow`: silence after the last frame that counts as drained when the server does not send `reply.audio_complete`.
    public init(opener: any BicycleSpeechSocketOpening, sink: any BicycleAudioSink,
                quietWindow: Duration = .milliseconds(400)) {
        self.opener = opener
        self.sink = sink
        self.quietWindow = quietWindow
    }

    // MARK: Session-scoped API

    /// Called at conversation start without awaiting, so Nari dials while nothing waits.
    @discardableResult
    public func connect(voice: String) async -> Bool {
        ModelTrace.choice(purpose: "tts", provider: "saral", model: voice,
                          host: URL(string: FastMode.baseURL)?.host, route: "saral.tts.v2")
        switch planConnect(voice: voice) {
        case .live:
            await setVoice(voice)
            return true
        case let .joining(task):
            return await task.value
        case let .starting(task):
            return await task.value
        }
    }

    public func disconnect() async {
        await cancel()
        let closing = takeSocketForDisconnect()
        closing.connect?.cancel()
        closing.loop?.cancel()
        closing.socket?.close(normally: true)
        sink.stop()
        if closing.socket != nil { Self.trace("Bicycle session socket closed") }
    }

    public func setBoard(_ board: String?) {
        lock.lock(); self.board = board; lock.unlock()
    }

    private func boardKey() -> String? {
        lock.lock(); defer { lock.unlock() }
        return board
    }

    /// No-op when unchanged or with no socket; a later connect sends the voice in `session.start`.
    public func setVoice(_ voice: String) async {
        guard let (socket, message) = voiceChange(to: voice) else { return }
        Self.trace("Bicycle session voice -> \(voice)")
        try? await socket.send(message)
    }

    // MARK: The speech chain

    public var supportsReplyChain: Bool {
        lock.lock(); defer { lock.unlock() }
        return socket != nil && features.contains(bicycleReplyGenerateFeature)
    }

    /// The reply's LLM stream as raw SSE lines, or `nil` when the chain cannot take it. A consumer
    /// that stops early cancels it on the server.
    public func generate(request: Data, filters: Data) async -> AsyncThrowingStream<String, Error>? {
        guard BicycleSpeechClientEvent.isJSONObject(request),
              BicycleSpeechClientEvent.isJSONObject(filters) else { return nil }
        let (lines, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        guard let planned = planGenerate(continuation) else {
            continuation.finish()
            return nil
        }
        let number = planned.number
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination else { return }
            self?.abandonChain(number)
        }
        if let stale = planned.superseded {
            Self.trace("Bicycle chain reply \(stale) superseded before release — cancelled")
            try? await planned.socket.send(BicycleSpeechClientEvent.cancel(reply: stale).json)
        }
        do {
            try await planned.socket.send(
                BicycleSpeechClientEvent.generate(
                    reply: number, request: request, filters: filters,
                    traceparent: TurnTracing.traceparent(path: "/v1/audio/speech/stream", record: false)).json)
        } catch {
            dropChain(number)
            return nil
        }
        Self.trace("Bicycle chain reply \(number) generating")
        return lines
    }

    // MARK: Reply-scoped API

    /// Reconnects first if needed. `onStart` is not called here: it means the first audio frame reached the device.
    public func beginReply(voice: String, kind: PlaybackKind = .reply,
                           onStart: @escaping @Sendable () -> Void) async -> Bool {
        let clock = ContinuousClock()
        let began = clock.now
        func ms(_ from: ContinuousClock.Instant) -> Int {
            let d = from.duration(to: clock.now)
            return Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000)
        }
        var steps: [String] = []
        // A fully played reply is over even before `reply.done` (sent 6–8 s after start); cancelling it would report it cut.
        if let heard = takeDrainedReply() {
            deliver(heard.completion)
            try? await heard.socket?.send(BicycleSpeechClientEvent.cancel(reply: heard.number).json)
            steps.append("drained_reply=\(ms(began))")
        }
        // Only an open reply is cancelled: stopping an idle speaker can take 3–25 s on device.
        var mark = clock.now
        if hasOpenReply() {
            await cancel()
            steps.append("cancel=\(ms(mark))")
        }
        if kind == .reply, let adopted = adoptPendingChain(onStart: onStart) {
            Self.trace("Bicycle reply \(adopted) is the generated reply — waiting for its first chunk to release it")
            return true
        }
        // Two attempts: the current socket, then a replacement. More would only delay the system-voice fallback.
        for attempt in 0..<2 {
            if !isSocketLive() {
                if attempt > 0 || replyCountSoFar() > 0 {
                    Self.trace("Bicycle session socket is gone — reconnecting for this reply")
                }
                mark = clock.now
                let connected = await connect(voice: voice)
                steps.append("connect=\(ms(mark))")
                guard connected else {
                    Self.trace("Bicycle reply open failed ms: \(steps.joined(separator: " ")) total=\(ms(began))")
                    return false
                }
            } else {
                // The server reads the voice at `reply.start`, so it is sent first.
                mark = clock.now
                await setVoice(voice)
                steps.append("voice=\(ms(mark))")
            }
            guard let started = startReply(onStart: onStart) else { continue }
            do {
                mark = clock.now
                try await started.socket.send(
                    BicycleSpeechClientEvent.replyStart(reply: started.number).json)
                steps.append("start_sent=\(ms(mark))")
            } catch {
                abandonReply(token: started.token)
                markSocketDead(epoch: started.epoch, failure: error.localizedDescription)
                continue
            }
            Self.trace("Bicycle reply \(started.number) started")
            Self.trace("Bicycle reply \(started.number) open ms: \(steps.joined(separator: " ")) total=\(ms(began))")
            return true
        }
        return false
    }

    /// Returns once the server has the text, never waiting for audio.
    public func enqueue(_ chunk: SpeechChunk) async {
        guard let (socket, messages) = nextAppend(for: chunk) else { return }
        for message in messages { try? await socket.send(message) }
        SpeechStart.mark(.sent, route: Self.speechRoute)
    }

    static var speechRoute: String {
        let host = URL(string: FastMode.baseURL)?.host ?? "?"
        let local = host == "localhost" || host == "127.0.0.1" || host == "::1" || host.hasSuffix(".local")
        return "\(local ? "saral-local" : "saral-cloud")(\(host))"
    }

    /// No per-text frame attribution on this wire: drained replies report `.complete`, cut ones
    /// `.cut` with heard text estimated by character share.
    public func enqueue(_ chunk: SpeechChunk, tag: UtteranceTag,
                        onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        guard let (socket, messages) = nextAppend(for: chunk, tag: tag, onPlayed: onPlayed) else {
            return
        }
        for message in messages { try? await socket.send(message) }
        SpeechStart.mark(.sent, route: Self.speechRoute)
    }

    /// `onStarted` fires at most once, outside the lock; exact with `sequence.started`, else estimated.
    public func enqueue(_ chunk: SpeechChunk, tag: UtteranceTag,
                        onStarted: @escaping @Sendable () -> Void,
                        onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        guard let (socket, messages) = nextAppend(
            for: chunk, tag: tag, onStarted: onStarted, onPlayed: onPlayed) else { return }
        for message in messages { try? await socket.send(message) }
        SpeechStart.mark(.sent, route: Self.speechRoute)
    }

    var sentTextStarts: [Int] {
        lock.lock(); defer { lock.unlock() }
        return textStarts
    }

    /// Does not wait for the audible tail. `onDrained` fires once, before `onPlaybackFinished`, unless the reply is cancelled first.
    public func finish(onPlaybackFinished: @escaping @Sendable () -> Void,
                       onDrained: (@Sendable () -> Void)? = nil) async {
        guard let (socket, messages) = markInputFinished(onPlaybackFinished, onDrained: onDrained) else {
            return
        }
        for message in messages { try? await socket.send(message) }
    }

    /// Without `reply.audio_complete` a drain is inferred from `quietWindow`, which a server stall mimics; such a drain is not certain.
    public var lastDrainWasCertain: Bool {
        lock.lock(); defer { lock.unlock() }
        return drainCertain
    }

    public var playedReplySeconds: Double? {
        lock.lock(); defer { lock.unlock() }
        guard replyNumber != nil else { return nil }
        return Double(playedSamples) / max(1, format.sampleRate * Double(max(1, format.channels)))
    }

    public func silenceNow() {
        lock.lock()
        let open = replyNumber != nil && !silenced
        if open { silenced = true }
        // An untaken generated reply belongs to the reply being interrupted; the server must not keep it.
        let untaken = takePendingChainLocked()
        lock.unlock()
        if let untaken {
            Task { try? await untaken.socket.send(BicycleSpeechClientEvent.cancel(reply: untaken.number).json) }
        }
        guard open else { return }
        sink.stop()
    }

    /// Local playback stops before anything is awaited. The socket stays open.
    public func cancel() async {
        let cancelled = takeForCancellation()
        sink.stop()
        guard let cancelled else { return }
        deliver(cancelled.reports)
        if let socket = cancelled.socket {
            // Sent after the speaker is silent; it only shortens the server's tail.
            try? await socket.send(BicycleSpeechClientEvent.cancel(reply: cancelled.number).json)
        }
        settle(.cancelled)
    }

    // MARK: The one-shot entry point

    /// `false` only when Bicycle failed before any audio. Without a mic session it opens and closes
    /// its own.
    public func speakOnce(_ chunk: SpeechChunk, voice: String,
                          onStart: @escaping @Sendable () -> Void) async -> Bool {
        // Normalised here too: Nari refuses a fragment that opens with whitespace. Empty is not a failure.
        guard !SpeechChunker.speakableText(chunk.text).isEmpty else { return true }
        let borrowed = isSocketLive()
        guard await beginReply(voice: voice, onStart: onStart) else { return false }
        await enqueue(chunk)
        await finish(onPlaybackFinished: {})
        let outcome = await awaitOutcome()
        if !borrowed { await disconnect() }
        switch outcome {
        case .finished, .cancelled:
            return true
        case let .failed(afterAudio):
            return afterAudio
        }
    }

    // MARK: Connecting

    private enum ConnectPlan {
        case live
        case joining(Task<Bool, Never>)
        case starting(Task<Bool, Never>)
    }

    /// Two `beginReply`s racing a fire-and-forget `connect` must not open two sockets.
    private func planConnect(voice: String) -> ConnectPlan {
        lock.lock()
        if let inFlight = connectTask { lock.unlock(); return .joining(inFlight) }
        if socket != nil { lock.unlock(); return .live }
        let epoch = connectEpoch
        let task = Task { [weak self] () -> Bool in
            guard let self else { return false }
            return await self.performConnect(voice: voice, epoch: epoch)
        }
        connectTask = task
        lock.unlock()
        return .starting(task)
    }

    private func performConnect(voice: String, epoch: Int) async -> Bool {
        let startedAt = Date()
        guard let socket = opener.openSocket() else {
            finishConnect()
            Self.trace("Bicycle session socket unavailable — no endpoint configured")
            return false
        }
        do {
            let (configured, offered) = try await handshake(socket, voice: voice)
            guard let live = adoptSocket(socket, voice: voice, features: offered, connectEpoch: epoch) else {
                socket.close(normally: true)
                return false
            }
            let loop = Task { [weak self] in await self?.consume(socket: socket, epoch: live) }
                as Task<Void, Never>
            adoptReceiveTask(loop, epoch: live)
            let milliseconds = Int(Date().timeIntervalSince(startedAt) * 1000)
            Self.trace("Bicycle session socket opened in \(milliseconds) ms — voice \(configured)")
            return true
        } catch {
            socket.close(normally: false)
            finishConnect()
            Self.trace("Bicycle session socket failed to open — \(error.localizedDescription)")
            return false
        }
    }

    private struct HandshakeFailed: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The deadline closes the socket: `receive()` is not cancellable, and closing makes it fail.
    private func handshake(_ socket: any BicycleSpeechSocket, voice: String) async throws
        -> (voice: String, features: [String]) {
        let board = boardKey()
        let start = BicycleSpeechClientEvent.sessionStart(
            voice: voice, board: board,
            reasoningContext: board.flatMap { BicycleReasoningContextStore.context(for: $0) }).json
        return try await withThrowingTaskGroup(of: (voice: String, features: [String]).self) { group in
            group.addTask {
                let features = try await Self.awaitCreated(socket)
                try await socket.send(start)
                return (try await Self.awaitConfigured(socket), features)
            }
            group.addTask {
                try await sleepWithoutStalling(for: .seconds(Self.handshakeBudget))
                socket.close(normally: false)
                throw HandshakeFailed(
                    message: "no session.configured in \(Int(Self.handshakeBudget)) s")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw HandshakeFailed(message: "the handshake produced nothing")
            }
            return first
        }
    }

    private static func awaitCreated(_ socket: any BicycleSpeechSocket) async throws -> [String] {
        while true {
            guard case let .text(text) = try await socket.receive() else { continue }
            switch BicycleSpeechServerEvent.decode(text) {
            case let .sessionCreated(features): return features
            case let .failure(message): throw HandshakeFailed(message: message)
            default: continue
            }
        }
    }

    private static func awaitConfigured(_ socket: any BicycleSpeechSocket) async throws -> String {
        while true {
            guard case let .text(text) = try await socket.receive() else { continue }
            switch BicycleSpeechServerEvent.decode(text) {
            case let .sessionConfigured(voice): return voice
            case let .failure(message): throw HandshakeFailed(message: message)
            default: continue
            }
        }
    }

    // MARK: The receive loop

    /// Frames for a reply other than the open one raced a cancel and are dropped (contract rule 3).
    private func consume(socket: any BicycleSpeechSocket, epoch: Int) async {
        while isLive(epoch) {
            let message: BicycleSocketMessage
            do {
                message = try await socket.receive()
            } catch {
                // The epoch tells a self-closed socket from a failure.
                guard isLive(epoch) else { return }
                markSocketDead(epoch: epoch, failure: error.localizedDescription)
                return
            }
            switch message {
            case let .binary(data):
                receiveAudio(data, epoch: epoch)
            case let .text(text):
                switch BicycleSpeechServerEvent.decode(text) {
                case let .responseStarted(reply, announced, exactStarts, audioComplete):
                    replyDidStart(reply: reply, format: announced, exactStarts: exactStarts,
                                  audioComplete: audioComplete, epoch: epoch)
                case let .replyAudioComplete(reply):
                    if let (socket, messages) = replyAudioDidComplete(reply: reply, epoch: epoch) {
                        for message in messages { try? await socket.send(message) }
                    }
                case let .sequenceStarted(reply, sequence, offset):
                    sequenceDidStart(reply: reply, sequence: sequence, offset: offset, epoch: epoch)
                case let .replyDone(reply, reason, message):
                    if let (socket, messages) = replyDidEnd(reply: reply, reason: reason, message: message,
                                                            epoch: epoch) {
                        for message in messages { try? await socket.send(message) }
                    }
                case let .llmLine(reply, line):
                    llmLineArrived(reply: reply, line: line, epoch: epoch)
                case let .sequenceText(reply, sequence, text):
                    sequenceTextArrived(reply: reply, sequence: sequence, text: text, epoch: epoch)
                case let .sessionConfigured(voice):
                    Self.trace("Bicycle session voice is \(voice)")
                case let .reasoningContext(board, context):
                    if let key = board.isEmpty ? boardKey() : board {
                        BicycleReasoningContextStore.save(context, for: key)
                        Self.trace("Bicycle reasoning context for board \(key) — \(context.count) characters")
                    }
                case let .failure(message):
                    markSocketDead(epoch: epoch, failure: message)
                    return
                case .sessionCreated, .other:
                    continue
                }
            }
        }
    }

    private func receiveAudio(_ data: Data, epoch: Int) {
        guard let token = audioToken(epoch: epoch) else { return }
        guard let samples = takeSamples(data, token: token) else { return }
        guard prepareSink(token: token) else { return }
        let accepted = registerScheduledFrame(token: token, samples: samples.count)
        guard accepted.isCurrent else { return }
        if accepted.isFirst {
            SpeechStart.mark(.bytes)
            lock.lock()
            let since = replyStartAt.map { $0.duration(to: .now) }
            let number = replyNumber
            lock.unlock()
            if let since {
                let ms = since.components.seconds * 1_000 + since.components.attoseconds / 1_000_000_000_000_000
                Self.trace("Bicycle reply \(number ?? 0) first audio byte \(ms)ms after reply.start")
            }
        }
        let count = samples.count
        sink.schedule(samples: samples) { [weak self] in
            self?.framePlayed(token: token, samples: count)
        }
        if accepted.isFirst {
            sink.startIfNeeded()
            accepted.onStart?()
        }
    }

    /// `32_768` so `Int16.min` maps to exactly -1 without clipping the negative rail.
    static func samples(fromPCM16LE data: Data) -> [Float] {
        var out = [Float]()
        out.reserveCapacity(data.count / 2)
        var index = data.startIndex
        while index + 1 < data.endIndex {
            let low = UInt16(data[index])
            let high = UInt16(data[index + 1])
            out.append(Float(Int16(bitPattern: low | (high << 8))) / 32_768)
            index += 2
        }
        return out
    }

    private static func trace(_ message: String) {
        FileHandle.standardError.write(Data("[canvas voice] \(message)\n".utf8))
    }

    // MARK: Locked helpers
    // No lock is held across a suspension: Swift 6 forbids `NSLock.lock()` in async bodies.

    private func adoptSocket(_ newSocket: any BicycleSpeechSocket, voice: String, features offered: [String],
                             connectEpoch epoch: Int) -> Int? {
        lock.lock()
        connectTask = nil
        guard connectEpoch == epoch else { lock.unlock(); return nil }
        socketEpoch += 1
        socket = newSocket
        receiveTask = nil
        requestedVoice = voice
        nextReply = 1
        features = Set(offered)
        let orphans = takeChainPartsLocked()
        let live = socketEpoch
        lock.unlock()
        Self.finish(orphans, failure: "the session socket was replaced")
        if offered.contains(bicycleReplyGenerateFeature) { Self.trace("Bicycle session offers reply.generate") }
        return live
    }

    /// The `connectEpoch` bump makes a dial in flight discard its socket.
    private func takeSocketForDisconnect()
        -> (socket: (any BicycleSpeechSocket)?, loop: Task<Void, Never>?,
            connect: Task<Bool, Never>?) {
        lock.lock(); defer { lock.unlock() }
        connectEpoch += 1
        let taken = (socket, receiveTask, connectTask)
        connectTask = nil
        socket = nil
        receiveTask = nil
        socketEpoch += 1
        requestedVoice = nil
        nextReply = 1
        features = []
        let orphans = takeChainPartsLocked()
        Self.finish(orphans, failure: "the conversation ended")
        return taken
    }

    private func finishConnect() {
        lock.lock(); connectTask = nil; lock.unlock()
    }

    private func adoptReceiveTask(_ task: Task<Void, Never>, epoch: Int) {
        lock.lock()
        if socketEpoch == epoch { receiveTask = task } else { task.cancel() }
        lock.unlock()
    }

    private func isLive(_ epoch: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return socketEpoch == epoch && socket != nil
    }

    private func isSocketLive() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return socket != nil
    }

    private func hasOpenReply() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return replyNumber != nil
    }

    private func replyCountSoFar() -> Int {
        lock.lock(); defer { lock.unlock() }
        return nextReply - 1
    }

    private func voiceChange(to voice: String) -> (any BicycleSpeechSocket, String)? {
        lock.lock(); defer { lock.unlock() }
        guard let socket, requestedVoice != voice else { return nil }
        requestedVoice = voice
        return (socket, BicycleSpeechClientEvent.sessionVoice(voice: voice).json)
    }

    private struct StartedReply {
        let socket: any BicycleSpeechSocket
        let number: Int
        let token: Int
        let epoch: Int
    }

    private func startReply(onStart: @escaping @Sendable () -> Void) -> StartedReply? {
        lock.lock()
        guard let socket else { lock.unlock(); return nil }
        let number = nextReply
        nextReply += 1
        let stale = resetForReplyLocked(number: number, onStart: onStart)
        replyStartAt = .now
        let started = StartedReply(
            socket: socket, number: number, token: generation, epoch: socketEpoch)
        lock.unlock()
        stale?.resume(returning: .cancelled)
        return started
    }

    /// Must be called with `lock` held. Returns the replaced reply's waiter, to resume outside the lock.
    private func resetForReplyLocked(number: Int, onStart: @escaping @Sendable () -> Void)
        -> CheckedContinuation<Outcome, Never>? {
        generation += 1
        replyNumber = number
        sequence = 0
        audioAllowed = false
        carry = Data()
        format = .expected
        preparedFormat = nil
        didStartPlayback = false
        self.onStart = onStart
        onPlaybackFinished = nil
        onDrained = nil
        inputFinished = false
        replyFinished = false
        audioCompleteAnnounced = false
        audioCompleteReceived = false
        lastAudioAt = nil
        scheduled = 0
        reports.removeAll()
        sentTexts.removeAll()
        scheduledSamples = 0
        playedSamples = 0
        silenced = false
        clearStartsLocked()
        clearChainStateLocked()
        oneShotOutcome = nil
        let stale = oneShotWaiter
        oneShotWaiter = nil
        return stale
    }

    /// Must be called with `lock` held.
    private func clearChainStateLocked() {
        chainMode = false
        released = false
        localTexts.removeAll()
        chainEnded = false
        sequenceBase = 0
        audioBase = 0
    }

    // MARK: The speech chain, locked

    private struct PlannedGenerate {
        let socket: any BicycleSpeechSocket
        let number: Int
        let superseded: Int?
    }

    private func planGenerate(_ lines: AsyncThrowingStream<String, Error>.Continuation) -> PlannedGenerate? {
        lock.lock()
        guard let socket, features.contains(bicycleReplyGenerateFeature),
              replyNumber == nil || inputFinished else {
            lock.unlock()
            return nil
        }
        let number = nextReply
        nextReply += 1
        // A generated reply nobody took is cancelled by the next one.
        let superseded = takePendingChainLocked()
        chainParts[number] = ChainPart(epoch: socketEpoch, lines: lines)
        pendingChain = number
        lock.unlock()
        if let superseded { superseded.lines?.finish() }
        return PlannedGenerate(socket: socket, number: number, superseded: superseded?.number)
    }

    private struct Untaken {
        let socket: any BicycleSpeechSocket
        let number: Int
        let lines: AsyncThrowingStream<String, Error>.Continuation?
    }

    /// Must be called with `lock` held.
    private func takePendingChainLocked() -> Untaken? {
        guard let number = pendingChain, let socket else { return nil }
        pendingChain = nil
        let part = chainParts.removeValue(forKey: number)
        return Untaken(socket: socket, number: number, lines: part?.lines)
    }

    /// Must be called with `lock` held.
    private func takeChainPartsLocked() -> [AsyncThrowingStream<String, Error>.Continuation] {
        let orphans = chainParts.values.filter { !$0.llmEnded }.map(\.lines)
        chainParts.removeAll()
        pendingChain = nil
        return orphans
    }

    private static func finish(_ orphans: [AsyncThrowingStream<String, Error>.Continuation], failure: String) {
        for lines in orphans { lines.finish(throwing: BicycleChainFailure(reply: 0, message: failure)) }
    }

    private func dropChain(_ number: Int) {
        lock.lock()
        let part = chainParts.removeValue(forKey: number)
        if pendingChain == number { pendingChain = nil }
        lock.unlock()
        part?.lines.finish()
    }

    /// A reply the player never took or never released is cancelled on the server; a released one is the player's to cancel.
    private func abandonChain(_ number: Int) {
        lock.lock()
        guard let part = chainParts[number], let socket else { lock.unlock(); return }
        let current = replyNumber == number && chainMode
        guard !part.adopted || (current && !released) else { lock.unlock(); return }
        if !part.adopted {
            chainParts[number] = nil
            if pendingChain == number { pendingChain = nil }
        }
        lock.unlock()
        Self.trace("Bicycle chain reply \(number) abandoned before release — cancelled")
        Task { try? await socket.send(BicycleSpeechClientEvent.cancel(reply: number).json) }
    }

    private func adoptPendingChain(onStart: @escaping @Sendable () -> Void) -> Int? {
        lock.lock()
        guard socket != nil, let number = pendingChain, var part = chainParts[number],
              part.epoch == socketEpoch else {
            lock.unlock()
            return nil
        }
        pendingChain = nil
        let stale = resetForReplyLocked(number: number, onStart: onStart)
        chainMode = true
        part.adopted = true
        chainParts[number] = part
        for text in part.texts {
            sentTexts.append(text)
            recordTextStartLocked(text)
        }
        lock.unlock()
        stale?.resume(returning: .cancelled)
        return number
    }

    private func llmLineArrived(reply: Int, line: String, epoch: Int) {
        lock.lock()
        guard var part = chainParts[reply], part.epoch == epoch, !part.llmEnded else {
            lock.unlock()
            return
        }
        let ended = line.trimmingCharacters(in: .whitespaces) == "data: [DONE]"
        part.llmEnded = ended
        chainParts[reply] = part
        lock.unlock()
        part.lines.yield(line)
        if ended { part.lines.finish() }
    }

    /// The heard estimate reads the server's text; player chunks match it by order, and mismatches are only logged.
    private func sequenceTextArrived(reply: Int, sequence: Int, text: String, epoch: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard var part = chainParts[reply], part.epoch == epoch else { return }
        if sequence != part.texts.count {
            Self.trace("Bicycle chain reply \(reply): sequence.text \(sequence) arrived as text \(part.texts.count)")
        }
        part.texts.append(text)
        chainParts[reply] = part
        guard replyNumber == reply, chainMode else { return }
        let index = sentTexts.count
        sentTexts.append(text)
        recordTextStartLocked(text)
        if localTexts.indices.contains(index), localTexts[index] != text {
            Self.trace("Bicycle chain reply \(reply): text \(index) differs — server \"\(text)\", "
                       + "Canvas \"\(localTexts[index])\"")
        }
    }

    /// Must be called with `lock` held. Continues a generated reply as a fed one: new `reply.start`, then every unspoken chunk.
    private func continueFedLocked(discardServerTexts: Bool, evenIfEmpty: Bool) -> [String] {
        guard chainMode, replyNumber != nil else { return [] }
        if discardServerTexts {
            sentTexts.removeAll()
            textStarts.removeAll()
            joinedCount = 0
            joinedLast = nil
            estimatedBegun = 0
            sequenceOffsets.removeAll()
        }
        let unspoken = Array(localTexts.dropFirst(sentTexts.count))
        guard !unspoken.isEmpty || evenIfEmpty else { return [] }
        let old = replyNumber ?? 0
        let number = nextReply
        nextReply += 1
        chainMode = false
        replyNumber = number
        sequence = 0
        sequenceBase = sentTexts.count
        audioBase = scheduledSamples / max(1, format.channels)
        audioAllowed = false
        replyFinished = false
        audioCompleteAnnounced = false
        audioCompleteReceived = false
        var messages = [BicycleSpeechClientEvent.replyStart(reply: number).json]
        for text in unspoken {
            messages.append(BicycleSpeechClientEvent.appendText(reply: number, sequence: sequence, text: text).json)
            sequence += 1
            sentTexts.append(text)
            recordTextStartLocked(text)
        }
        if inputFinished {
            messages.append(BicycleSpeechClientEvent.endInput(reply: number, sequence: sequence).json)
            sequence += 1
        }
        Self.trace("Bicycle chain reply \(old) goes on as reply \(number), fed by Canvas: \(unspoken.count) texts")
        return messages
    }

    private func abandonReply(token: Int) {
        lock.lock()
        if generation == token { clearReplyLocked() }
        lock.unlock()
    }

    private func replyDidStart(reply: Int, format announced: BicycleAudioFormat, exactStarts exact: Bool,
                               audioComplete announcesComplete: Bool, epoch: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard socketEpoch == epoch, replyNumber == reply else { return }
        format = announced
        audioAllowed = true
        exactStarts = exact
        audioCompleteAnnounced = announcesComplete
    }

    /// For a generated reply this also ends the server's text; extra player chunks continue in a fed reply.
    private func replyAudioDidComplete(reply: Int, epoch: Int) -> (any BicycleSpeechSocket, [String])? {
        lock.lock()
        guard socketEpoch == epoch, replyNumber == reply else { lock.unlock(); return nil }
        if chainMode {
            chainEnded = true
            let messages = continueFedLocked(discardServerTexts: false, evenIfEmpty: false)
            if !messages.isEmpty, let socket {
                lock.unlock()
                return (socket, messages)
            }
        }
        audioCompleteReceived = true
        let drained = takeDrainedCallbackLocked()
        lock.unlock()
        drained?()
        return nil
    }

    private func sequenceDidStart(reply: Int, sequence: Int, offset: Int, epoch: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard socketEpoch == epoch, replyNumber == reply else { return }
        sequenceOffsets[sequenceBase + sequence] = audioBase + offset
    }

    private func replyDidEnd(reply: Int, reason: BicycleReplyEndReason, message: String?,
                             epoch: Int) -> (any BicycleSpeechSocket, [String])? {
        lock.lock()
        var lines: AsyncThrowingStream<String, Error>.Continuation?
        var linesFailed = false
        if let part = chainParts[reply], part.epoch == epoch {
            chainParts[reply] = nil
            if pendingChain == reply { pendingChain = nil }
            if !part.llmEnded { lines = part.lines }
            linesFailed = reason == .error
        }
        let chainOpen = socketEpoch == epoch && replyNumber == reply && chainMode
        var messages: [String] = []
        if chainOpen {
            chainEnded = true
            if reason == .error, !didStartPlayback {
                // A failed chain is retried on the fed path; nothing was heard, so every chunk goes
                // again.
                messages = continueFedLocked(discardServerTexts: true, evenIfEmpty: true)
            } else if reason != .error {
                messages = continueFedLocked(discardServerTexts: false, evenIfEmpty: false)
            }
        }
        lock.unlock()
        if let lines {
            if linesFailed {
                lines.finish(throwing: BicycleChainFailure(reply: reply, message: message ?? "no message"))
            } else {
                lines.finish()
            }
        }
        if chainOpen, reason == .error {
            Self.trace("Bicycle chain reply \(reply) failed — \(message ?? "no message")")
        }
        if !messages.isEmpty {
            lock.lock()
            let socket = self.socket
            lock.unlock()
            return socket.map { ($0, messages) }
        }
        lock.lock()
        guard socketEpoch == epoch, replyNumber == reply else { lock.unlock(); return nil }
        let token = generation
        guard reason != .error else {
            lock.unlock()
            // Reply-level: the socket stays up.
            terminate(token: token, failure: message ?? "Bicycle Cloud could not speak this reply")
            return nil
        }
        replyFinished = true
        audioAllowed = false
        let started = dueStartsLocked()
        let completion = completeIfDrainedLocked()
        lock.unlock()
        for callback in started { callback() }
        deliver(completion)
        return nil
    }

    private func audioToken(epoch: Int) -> Int? {
        lock.lock(); defer { lock.unlock() }
        guard socketEpoch == epoch, replyNumber != nil, audioAllowed else { return nil }
        return generation
    }

    private func nextAppend(for chunk: SpeechChunk, tag: UtteranceTag? = nil,
                            onStarted: (@Sendable () -> Void)? = nil,
                            onPlayed: (@Sendable (UtterancePlayback) -> Void)? = nil)
        -> (any BicycleSpeechSocket, [String])? {
        let spoken = SpeechChunker.speakableText(chunk.text)
        lock.lock()
        // An empty text must not burn a sequence number: the server counts appends. Nothing may
        // follow `input_text.end`.
        guard let socket, let reply = replyNumber, !inputFinished, !spoken.isEmpty else {
            if inputFinished, replyNumber != nil {
                Self.trace("Bicycle reply \(replyNumber ?? 0): text after input end not sent")
            }
            lock.unlock()
            if let tag { onPlayed?(UtterancePlayback(tag: tag, outcome: .cut, isEstimated: true)) }
            return nil
        }
        if chainMode {
            // The server already has this text; the chunk only matches its sequence. The first one releases the held audio.
            let index = localTexts.count
            localTexts.append(spoken)
            if sentTexts.indices.contains(index), sentTexts[index] != spoken {
                Self.trace("Bicycle chain reply \(reply): text \(index) differs — server \"\(sentTexts[index])\", "
                           + "Canvas \"\(spoken)\"")
            }
            if let onStarted { pendingStarts.append((textIndex: index, callback: onStarted)) }
            if let tag, let onPlayed {
                reports.append(PendingReport(tag: tag, callback: onPlayed, textIndex: index))
            }
            var messages: [String] = []
            if chainEnded {
                messages = continueFedLocked(discardServerTexts: false, evenIfEmpty: false)
            } else if !released {
                released = true
                messages.append(BicycleSpeechClientEvent.release(reply: reply).json)
                Self.trace("Bicycle chain reply \(reply) released")
            }
            lock.unlock()
            return (socket, messages)
        }
        let message = BicycleSpeechClientEvent
            .appendText(reply: reply, sequence: sequence, text: spoken).json
        sequence += 1
        sentTexts.append(spoken)
        // `sequence.started` maps to a text by index (offset by `sequenceBase`).
        assert(sequenceBase + sequence - 1 == sentTexts.count - 1, "sequence and text index diverged")
        recordTextStartLocked(spoken)
        if let onStarted {
            pendingStarts.append((textIndex: sentTexts.count - 1, callback: onStarted))
        }
        if let tag, let onPlayed {
            reports.append(PendingReport(tag: tag, callback: onPlayed, textIndex: sentTexts.count - 1))
        }
        lock.unlock()
        return (socket, [message])
    }

    private func markInputFinished(_ callback: @escaping @Sendable () -> Void,
                                   onDrained drained: (@Sendable () -> Void)? = nil)
        -> (any BicycleSpeechSocket, [String])? {
        lock.lock()
        guard let socket, let reply = replyNumber else {
            if drained != nil { drainCertain = true }
            lock.unlock()
            drained?()
            callback()
            return nil
        }
        onPlaybackFinished = callback
        onDrained = drained
        inputFinished = true
        var messages: [String] = []
        if chainMode {
            if !released, !chainEnded {
                released = true
                messages.append(BicycleSpeechClientEvent.release(reply: reply).json)
            }
        } else {
            messages.append(BicycleSpeechClientEvent.endInput(reply: reply, sequence: sequence).json)
            sequence += 1
        }
        let completion = completeIfDrainedLocked()
        let nowDrained = completion == nil ? takeDrainedCallbackLocked() : nil
        let recheck = completion == nil && nowDrained == nil ? quietRecheckLocked() : nil
        lock.unlock()
        deliver(completion)
        nowDrained?()
        if let recheck { scheduleDrainRecheck(recheck) }
        return (socket, messages)
    }

    /// Must be called with `lock` held.
    private func takeDrainedCallbackLocked() -> (@Sendable () -> Void)? {
        guard replyNumber != nil, !silenced, inputFinished, didStartPlayback, scheduled == 0,
              onDrained != nil, audioIsCompleteLocked() else { return nil }
        let callback = onDrained
        onDrained = nil
        drainCertain = audioCompleteAnnounced
        Self.trace("Bicycle reply \(replyNumber ?? 0) drained — every scheduled sample played before reply.done"
                   + (audioCompleteAnnounced ? "" : " (no frame for the quiet window; not confirmed)"))
        return callback
    }

    /// Must be called with `lock` held.
    private func audioIsCompleteLocked() -> Bool {
        if audioCompleteAnnounced { return audioCompleteReceived }
        guard let last = lastAudioAt else { return true }
        return last.duration(to: .now) >= quietWindow
    }

    /// Must be called with `lock` held.
    private func quietRecheckLocked() -> (token: Int, after: Duration)? {
        guard replyNumber != nil, !silenced, inputFinished, didStartPlayback, scheduled == 0, onDrained != nil,
              !audioCompleteAnnounced, let last = lastAudioAt else { return nil }
        let left = quietWindow - last.duration(to: .now)
        guard left > .zero else { return nil }
        return (generation, left)
    }

    private func scheduleDrainRecheck(_ recheck: (token: Int, after: Duration)) {
        Task { [weak self] in
            try? await sleepWithoutStalling(for: recheck.after)
            self?.recheckDrained(token: recheck.token)
        }
    }

    private func recheckDrained(token: Int) {
        lock.lock()
        guard generation == token else { lock.unlock(); return }
        let drained = takeDrainedCallbackLocked()
        let again = drained == nil ? quietRecheckLocked() : nil
        lock.unlock()
        drained?()
        if let again { scheduleDrainRecheck(again) }
    }

    private func takeSamples(_ data: Data, token: Int) -> [Float]? {
        lock.lock(); defer { lock.unlock() }
        guard generation == token else { return nil }
        carry.append(data)
        let usable = carry.count - (carry.count % 2)
        guard usable > 0 else { return nil }
        let samples = Self.samples(fromPCM16LE: carry.prefix(usable))
        carry.removeFirst(usable)
        return samples.isEmpty ? nil : samples
    }

    /// A device that cannot start ends the reply rather than silently dropping frames.
    private func prepareSink(token: Int) -> Bool {
        lock.lock()
        guard generation == token else { lock.unlock(); return false }
        let wanted = format
        let already = preparedFormat
        lock.unlock()
        guard already != wanted else { return true }
        do {
            try sink.prepare(format: wanted)
        } catch {
            terminate(token: token, failure: error.localizedDescription)
            return false
        }
        lock.lock()
        if generation == token { preparedFormat = wanted }
        lock.unlock()
        return true
    }

    private func registerScheduledFrame(token: Int, samples: Int)
        -> (isCurrent: Bool, isFirst: Bool, onStart: (@Sendable () -> Void)?) {
        lock.lock(); defer { lock.unlock() }
        guard generation == token, !silenced else { return (false, false, nil) }
        scheduled += 1
        scheduledSamples += samples
        lastAudioAt = .now
        guard !didStartPlayback else { return (true, false, nil) }
        didStartPlayback = true
        let callback = onStart
        onStart = nil
        return (true, true, callback)
    }

    private func framePlayed(token: Int, samples: Int) {
        lock.lock()
        guard generation == token else { lock.unlock(); return }
        scheduled = max(0, scheduled - 1)
        // A silenced reply's callbacks are discarded buffers; none may start, drain or complete a
        // text.
        guard !silenced else { lock.unlock(); return }
        playedSamples += samples
        let started = dueStartsLocked()
        let completion = completeIfDrainedLocked()
        let drained = completion == nil ? takeDrainedCallbackLocked() : nil
        let recheck = completion == nil && drained == nil ? quietRecheckLocked() : nil
        lock.unlock()
        for callback in started { callback() }
        drained?()
        deliver(completion)
        if let recheck { scheduleDrainRecheck(recheck) }
    }

    // MARK: Per-text starts

    /// Must be called with `lock` held. Same spacing rule as `joinSent`.
    private func recordTextStartLocked(_ text: String) {
        if let last = joinedLast, let first = text.first, !last.isWhitespace, !first.isWhitespace {
            joinedCount += 1
        }
        textStarts.append(joinedCount)
        joinedCount += text.count
        if let last = text.last { joinedLast = last }
    }

    /// Must be called with `lock` held.
    private func clearStartsLocked() {
        exactStarts = false
        sequenceOffsets.removeAll()
        textStarts.removeAll()
        joinedCount = 0
        estimatedBegun = 0
        joinedLast = nil
        pendingStarts.removeAll()
    }

    /// Must be called with `lock` held. Exact mode waits for `sequence.started`; it falls back to the estimate only if none ever came.
    private func dueStartsLocked() -> [@Sendable () -> Void] {
        guard !pendingStarts.isEmpty, !silenced, playedSamples > 0 else { return [] }
        var due = 0
        if exactStarts, !sequenceOffsets.isEmpty {
            let channels = max(1, format.channels)
            for (index, pending) in pendingStarts.enumerated() {
                if let offset = sequenceOffsets[pending.textIndex], playedSamples >= offset * channels {
                    due = index + 1
                }
            }
        } else {
            let played = Double(playedSamples) / max(1, format.sampleRate * Double(max(1, format.channels)))
            let allAudio = replyFinished && scheduledSamples > 0 && joinedCount > 0
                ? (samples: scheduledSamples, characters: joinedCount) : nil
            while estimatedBegun < textStarts.count,
                  Self.hasStarted(characterStart: textStarts[estimatedBegun], playedSamples: playedSamples,
                                  allAudio: allAudio, playedSeconds: played,
                                  rate: Self.fallbackCharactersPerSecond) {
                estimatedBegun += 1
            }
            due = pendingStarts.prefix { $0.textIndex < estimatedBegun }.count
        }
        guard due > 0 else { return [] }
        let started = pendingStarts.prefix(due).map(\.callback)
        pendingStarts.removeFirst(due)
        return started
    }

    static func startedTextCount(starts: [Int], playedSeconds: Double, rate: Double) -> Int {
        starts.prefix {
            hasStarted(characterStart: $0, playedSamples: 0, allAudio: nil, playedSeconds: playedSeconds, rate: rate)
        }.count
    }

    /// Once all audio has arrived, due by character share (rate-independent); before that `rate` stands in.
    static func hasStarted(characterStart start: Int, playedSamples: Int,
                           allAudio: (samples: Int, characters: Int)?,
                           playedSeconds: Double, rate: Double) -> Bool {
        if let allAudio, allAudio.characters > 0 {
            return Double(playedSamples) + 1e-9
                >= Double(start) / Double(allAudio.characters) * Double(allAudio.samples)
        }
        return Double(start) <= playedSeconds * rate + 1e-9
    }

    /// Must be called with `lock` held. Over only when input is closed, the server ended the audio and the device played the last buffer.
    private func completeIfDrainedLocked() -> Completion? {
        // A silenced reply is cut, never complete: its buffers were discarded, not played.
        guard replyNumber != nil, !silenced, inputFinished, replyFinished, scheduled == 0 else { return nil }
        if onDrained != nil { drainCertain = true }
        let completion = Completion(
            reports: deliveriesLocked(outcome: .complete), drained: onDrained,
            finished: onPlaybackFinished, settle: .finished)
        clearReplyLocked()
        return completion
    }

    /// The socket is not touched; only `markSocketDead` and `disconnect` end it.
    private func terminate(token: Int, failure: String) {
        lock.lock()
        guard generation == token else { lock.unlock(); return }
        let afterAudio = didStartPlayback
        if onDrained != nil { drainCertain = true }
        let completion = Completion(
            reports: deliveriesLocked(outcome: .cut), drained: onDrained, finished: onPlaybackFinished,
            settle: .failed(afterAudio: afterAudio))
        clearReplyLocked()
        lock.unlock()
        // The device keeps what it already has, so a transient server hiccup is not audible.
        Self.trace("Bicycle Cloud reply ended — \(failure)")
        deliver(completion)
    }

    private func markSocketDead(epoch: Int, failure: String) {
        lock.lock()
        guard socketEpoch == epoch else { lock.unlock(); return }
        socketEpoch += 1
        socket = nil
        receiveTask = nil
        requestedVoice = nil
        features = []
        let orphans = takeChainPartsLocked()
        let openReply: Int? = replyNumber == nil ? nil : generation
        lock.unlock()
        Self.finish(orphans, failure: failure)
        Self.trace("Bicycle session socket lost — \(failure)")
        if let openReply { terminate(token: openReply, failure: failure) }
    }

    private struct Cancelled {
        let socket: (any BicycleSpeechSocket)?
        let number: Int
        let reports: [Delivery]
    }

    private func takeForCancellation() -> Cancelled? {
        lock.lock(); defer { lock.unlock() }
        guard let number = replyNumber else { return nil }
        let cancelled = Cancelled(
            socket: socket, number: number, reports: deliveriesLocked(outcome: .cut))
        clearReplyLocked()
        return cancelled
    }

    private struct DrainedReply {
        let socket: (any BicycleSpeechSocket)?
        let number: Int
        let completion: Completion
    }

    private func takeDrainedReply() -> DrainedReply? {
        lock.lock(); defer { lock.unlock() }
        // An empty device in a gap between frames is not the reply's end.
        guard let number = replyNumber, !silenced, inputFinished, didStartPlayback, scheduled == 0,
              audioIsCompleteLocked()
        else { return nil }
        if onDrained != nil { drainCertain = audioCompleteAnnounced }
        let completion = Completion(
            reports: deliveriesLocked(outcome: .complete), drained: onDrained,
            finished: onPlaybackFinished, settle: .finished)
        clearReplyLocked()
        Self.trace("Bicycle reply \(number) played to its end before reply.done — reported complete")
        return DrainedReply(socket: socket, number: number, completion: completion)
    }

    // MARK: Heard text from played time

    /// Characters per second; typical conversational rate for Nari's voices.
    public static let fallbackCharactersPerSecond = 14.0
    /// A cut while the server is still generating reads ~100 chars/s; values outside this band are not a speaking rate.
    static let plausibleCharactersPerSecond = 8.0...20.0
    /// Seconds.
    static let minimumMeasuredSeconds = 1.0
    /// Seconds.
    static let minimumHeardSeconds = 0.3
    static let frameSeconds = Double(UtterancePlayback.frameMilliseconds) / 1000

    static func speakingRate(characters: Int, scheduledSeconds: Double) -> Double {
        guard characters > 0, scheduledSeconds >= minimumMeasuredSeconds else {
            return fallbackCharactersPerSecond
        }
        let measured = Double(characters) / scheduledSeconds
        return min(max(measured, plausibleCharactersPerSecond.lowerBound),
                   plausibleCharactersPerSecond.upperBound)
    }

    static func heardPrefix(of text: String, playedSeconds: Double, rate: Double) -> String {
        guard playedSeconds >= minimumHeardSeconds else { return "" }
        let characters = Array(text)
        let heard = min(characters.count, Int(playedSeconds * rate))
        var end = heard
        if heard < characters.count, !characters[heard].isWhitespace {
            // Mid-word: the word is not heard until it is over.
            end = characters[..<heard].lastIndex(where: \.isWhitespace) ?? 0
        }
        return String(characters[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Canvas sends one word per text, so a plain join runs words together and `heardPrefix` finds no whitespace.
    static func joinSent(_ texts: [String]) -> (joined: String, starts: [Int]) {
        var joined = ""
        var starts: [Int] = []
        var count = 0
        for text in texts {
            if let last = joined.last, let first = text.first,
               !last.isWhitespace, !first.isWhitespace {
                joined.append(" ")
                count += 1
            }
            starts.append(count)
            joined += text
            count += text.count
        }
        return (joined, starts)
    }

    /// Must be called with `lock` held. Frame counts are estimates by character share: the audio is one body.
    private func deliveriesLocked(outcome: UtterancePlayback.Outcome) -> [Delivery] {
        let perSample = max(1, format.sampleRate * Double(max(1, format.channels)))
        let scheduledSeconds = Double(scheduledSamples) / perSample
        let playedSeconds = Double(playedSamples) / perSample
        let (full, starts) = Self.joinSent(sentTexts)
        let total = full.count
        let rate = Self.speakingRate(characters: total, scheduledSeconds: scheduledSeconds)
        let heardCharacters = outcome == .complete
            ? Double(total) : min(Double(total), playedSeconds * rate)
        let totalFrames = scheduledSeconds / Self.frameSeconds
        let heard: HeardEstimate? = outcome == .cut && didStartPlayback
            ? HeardEstimate(
                playedSeconds: playedSeconds,
                text: Self.heardPrefix(of: full, playedSeconds: playedSeconds, rate: rate))
            : nil

        return reports.map { report in
            let start = starts.indices.contains(report.textIndex) ? starts[report.textIndex] : 0
            let length = sentTexts.indices.contains(report.textIndex)
                ? sentTexts[report.textIndex].count : 0
            let share = total > 0 ? Double(length) / Double(total) : 0
            let generated = Int((totalFrames * share).rounded())
            let fraction = length > 0
                ? min(1, max(0, (heardCharacters - Double(start)) / Double(length))) : 0
            let played = outcome == .complete ? generated : Int(Double(generated) * fraction)
            let playback = UtterancePlayback(
                tag: report.tag, outcome: outcome,
                framesGenerated: generated, framesPlayed: played, heard: heard,
                isEstimated: true)
            return (report.callback, playback)
        }
    }

    /// The generation bump is the barge-in mechanism: it strands the ~2 s of frames that keep arriving after cancel.
    private func clearReplyLocked() {
        if let number = replyNumber, !sentTexts.isEmpty {
            SpeechTrace.said(source: "session-reply", owner: reports.first?.tag.owner,
                             text: Self.joinSent(sentTexts).joined,
                             extra: " reply=\(number) texts=\(sentTexts.count)")
        }
        generation += 1
        replyNumber = nil
        audioAllowed = false
        reports.removeAll()
        sentTexts.removeAll()
        scheduledSamples = 0
        playedSamples = 0
        silenced = false
        clearStartsLocked()
        onStart = nil
        onPlaybackFinished = nil
        onDrained = nil
        carry = Data()
        didStartPlayback = false
        inputFinished = false
        replyFinished = false
        audioCompleteAnnounced = false
        audioCompleteReceived = false
        lastAudioAt = nil
        scheduled = 0
        preparedFormat = nil
        clearChainStateLocked()
    }

    private struct Completion {
        let reports: [Delivery]
        var drained: (@Sendable () -> Void)? = nil
        let finished: (@Sendable () -> Void)?
        let settle: Outcome
    }

    /// Runs outside the lock: a report reaches `SpeechQueue`, and running it under the audio lock would deadlock.
    private func deliver(_ completion: Completion?) {
        guard let completion else { return }
        deliver(completion.reports)
        completion.drained?()
        completion.finished?()
        settle(completion.settle)
    }

    private func deliver(_ pending: [Delivery]) {
        for delivery in pending { delivery.callback(delivery.playback) }
    }

    // MARK: The one-shot outcome

    private func settle(_ outcome: Outcome) {
        lock.lock()
        if let waiter = oneShotWaiter {
            oneShotWaiter = nil
            lock.unlock()
            waiter.resume(returning: outcome)
        } else {
            oneShotOutcome = outcome
            lock.unlock()
        }
    }

    private func awaitOutcome() async -> Outcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
            lock.lock()
            if let settled = oneShotOutcome {
                oneShotOutcome = nil
                lock.unlock()
                continuation.resume(returning: settled)
            } else {
                oneShotWaiter = continuation
                lock.unlock()
            }
        }
    }
}
