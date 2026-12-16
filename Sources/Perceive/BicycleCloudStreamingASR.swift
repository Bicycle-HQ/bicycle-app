import Foundation
import Base
import Runtime
import PerceiveCore

// MARK: - The wire

/// A protocol so the handshake and turn bookkeeping are testable without a running Bicycle server.
public protocol BicycleTranscriptionSocket: Sendable {
    func send(text: String) async throws
    func send(binary: Data) async throws
    func receive() async throws -> BicycleSocketMessage
    func close(normally: Bool)
}

public protocol BicycleTranscriptionSocketOpening: Sendable {
    func openTranscriptionSocket() -> (any BicycleTranscriptionSocket)?
}

/// Canvas reads only the text; its own VAD decides where a turn ends.
public enum FluxTurnEvent: String, Sendable, Equatable {
    case startOfTurn = "StartOfTurn"
    case update = "Update"
    case eagerEndOfTurn = "EagerEndOfTurn"
    case turnResumed = "TurnResumed"
    case endOfTurn = "EndOfTurn"

    /// The shared tracker's name for this event; an `Update` has none.
    var transcriptEvent: TranscriptEvent? {
        switch self {
        case .startOfTurn: .startOfTurn
        case .update: nil
        case .eagerEndOfTurn: .eagerEndOfTurn
        case .turnResumed: .turnResumed
        case .endOfTurn: .endOfTurn
        }
    }
}

/// Rendered by hand so the wire bytes are readable here.
public enum BicycleTranscriptionClientEvent: Sendable, Equatable {
    case sessionStart(keyterms: [String]?)
    case sessionEnd
    /// Asks the server to flush the open turn as an `EndOfTurn` now.
    case turnFinalize

    public var json: String {
        switch self {
        case let .sessionStart(keyterms):
            var body = #"{"type":"session.start","encoding":"linear16","sample_rate":16000"#
            if let keyterms, !keyterms.isEmpty,
               let data = try? JSONSerialization.data(withJSONObject: keyterms),
               let array = String(data: data, encoding: .utf8) {
                body += #","keyterms":"# + array
            }
            return body + "}"
        case .sessionEnd:
            return #"{"type":"session.end"}"#
        case .turnFinalize:
            return #"{"type":"turn.finalize"}"#
        }
    }
}

public enum BicycleTranscriptionServerEvent: Sendable, Equatable {
    case sessionCreated
    case sessionConfigured(model: String, sampleRate: Int)
    case transcript(turn: Int, event: FluxTurnEvent, text: String, audioEnd: Double?)
    case sessionDone
    /// The server closes the socket after it.
    case failure(String)
    case other(String)

    public static func decode(_ text: String) -> BicycleTranscriptionServerEvent {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else { return .other(text) }

        switch type {
        case "session.created":
            return .sessionCreated
        case "session.configured":
            return .sessionConfigured(
                model: object["model"] as? String ?? "",
                sampleRate: (object["sample_rate"] as? NSNumber)?.intValue ?? 16_000)
        case "transcript":
            guard let turn = (object["turn"] as? NSNumber)?.intValue,
                  let name = object["event"] as? String,
                  let event = FluxTurnEvent(rawValue: name)
            else { return .other(text) }
            return .transcript(
                turn: turn, event: event,
                text: object["text"] as? String ?? "",
                audioEnd: (object["audio_end_s"] as? NSNumber)?.doubleValue)
        case "session.done":
            return .sessionDone
        case "error":
            return .failure(object["message"] as? String ?? "Bicycle Cloud reported an error")
        default:
            return .other(text)
        }
    }
}

// MARK: - how long the final words are waited for

/// Wait after finalize; VAD silence does not count. `CANVAS_ASR_FINAL_SILENCE_MS`, then `.env`, default 500 ms, capped at 2 s.
public enum ASRFinalSilence {
    public static let variable = "CANVAS_ASR_FINAL_SILENCE_MS"
    public static let defaultMilliseconds = 500

    public static func milliseconds(environment: [String: String], dotEnv: [String: String]) -> Int {
        guard let raw = environment[variable] ?? dotEnv[variable],
              let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)), value >= 0
        else { return defaultMilliseconds }
        return value
    }

    public static let configured: Duration = .milliseconds(milliseconds(
        environment: ProcessInfo.processInfo.environment,
        dotEnv: DotEnv.parse(at: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env"))))
}

// MARK: - The recogniser

/// Only Flux's text is used; the turn boundary is Canvas's VAD. One socket per mic session; a dead
/// socket is replaced once, on the next `append`.
public actor BicycleCloudStreamingASR: StreamingTranscribing {

    public static let sampleRate = 16_000.0
    public static let subprotocol = "saral.asr.v1"
    public static let path = "/v1/audio/transcription/ws"

    /// Flux reports `audio_end_s` at its own frame granularity.
    static let coverageTolerance = 0.1
    static let reconnectCooldown: Duration = .seconds(1)

    public struct Failure: Error, LocalizedError, Sendable {
        public let message: String
        public var errorDescription: String? { message }
    }

    public static func endpoint(baseURL: String) -> URL? {
        var url = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if url.hasPrefix("https://") { url = "wss://" + url.dropFirst("https://".count) }
        else if url.hasPrefix("http://") { url = "ws://" + url.dropFirst("http://".count) }
        return URL(string: url + path)
    }

    private let opener: any BicycleTranscriptionSocketOpening
    private let keyterms: [String]?
    private let handshakeBudget: Duration
    private let confirmBudget: Duration
    private let finalSilence: Duration
    private let trace: @Sendable (String) -> Void

    private var socket: (any BicycleTranscriptionSocket)?
    /// Bumped on replace or death so an old receive loop cannot touch its successor's state.
    private var epoch = 0
    private var receiveTask: Task<Void, Never>?
    private var connecting: Task<Void, Error>?
    private var lastConnectFailure: ContinuousClock.Instant?
    private var sessionDone = false

    /// Same clock as Flux's `audio_end_s`.
    private var secondsSent = 0.0
    private var audioCoveredTo = 0.0

    /// The Flux turns since the last confirm or reset (`FluxTurnText`, shared with the web core).
    private var turns = FluxTurnText()
    private var loggedIgnoredTurn: Int?
    private var finalizeSentAt: ContinuousClock.Instant?
    private var finalSinceFinalize = false
    private var silenceAtFinalize: TimeInterval?
    private var finalizeOperationID: UUID?
    private var transcriptGeneration = 0
    private var finalizeTurns: Set<Int> = []
    private var finalizeAudioEnd = 0.0
    /// Throttles Update logging to one line per change per 200 ms.
    private var lastEventLog: [Int: (chars: Int, at: ContinuousClock.Instant)] = [:]

    public init(
        opener: any BicycleTranscriptionSocketOpening,
        keyterms: [String]? = nil,
        handshakeBudget: Duration = .seconds(5),
        confirmBudget: Duration = .milliseconds(300),
        finalSilence: Duration = ASRFinalSilence.configured,
        trace: (@Sendable (String) -> Void)? = nil
    ) {
        self.opener = opener
        self.keyterms = keyterms
        self.handshakeBudget = handshakeBudget
        self.confirmBudget = confirmBudget
        self.finalSilence = min(max(.zero, finalSilence), .seconds(2))
        if let trace {
            self.trace = trace
        } else if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" {
            self.trace = { message in
                FileHandle.standardError.write(Data("[canvas asr] \(message)\n".utf8))
            }
        } else {
            self.trace = { _ in }
        }
    }

    deinit {
        receiveTask?.cancel()
        socket?.close(normally: true)
    }

    // MARK: StreamingTranscribing

    public func prepare() async throws {
        try await ensureConnected()
    }

    public func append(_ audio: CapturedAudio) async throws {
        let pcm = Self.linear16(from: audio)
        guard !pcm.isEmpty else { return }
        let seconds = Double(pcm.count / 2) / Self.sampleRate
        var reconnected = false
        while true {
            if socket == nil {
                guard !reconnected else {
                    throw Failure(message: "Bicycle Cloud speech recognition lost its connection")
                }
                reconnected = true
                if let lastConnectFailure,
                   ContinuousClock.now - lastConnectFailure < Self.reconnectCooldown {
                    throw Failure(message: "Bicycle Cloud speech recognition is not connected")
                }
                trace("bicycle socket is gone — reconnecting")
                log("socket reconnecting")
                try await ensureConnected()
            }
            guard let live = socket else { continue }
            let liveEpoch = epoch
            MicChainDiag.noteQoS(stage: "asr")
            let sendStart = DispatchTime.now().uptimeNanoseconds
            do {
                try await live.send(binary: pcm)
                MicChainDiag.socketSent(
                    bytes: pcm.count, ms: Double(DispatchTime.now().uptimeNanoseconds &- sendStart) / 1e6,
                    failed: false)
                MicChainDiag.record(.toASR, pcm16: pcm)
                if liveEpoch == epoch { secondsSent += seconds }
                return
            } catch {
                MicChainDiag.socketSent(
                    bytes: pcm.count, ms: Double(DispatchTime.now().uptimeNanoseconds &- sendStart) / 1e6,
                    failed: true)
                socketDied(epoch: liveEpoch, reason: error.localizedDescription)
                if reconnected {
                    throw Failure(message: "Bicycle Cloud speech recognition lost its connection")
                }
            }
        }
    }

    public func volatileTranscript() async -> String {
        currentText()
    }

    /// Installs ownership before awaiting the socket so a fast final cannot be missed.
    public func finalizeTurn(operationID: UUID, silence: TimeInterval? = nil) async -> Bool {
        if finalizeOperationID == operationID { return true }
        guard finalizeOperationID == nil, let live = socket else { return false }
        let liveEpoch = epoch
        let generation = transcriptGeneration
        finalizeOperationID = operationID
        finalizeSentAt = ContinuousClock.now
        finalizeTurns = Set(turns.openTurns.keys)
        finalizeAudioEnd = secondsSent
        // Ended text with no open turn adding words is already final; an empty placeholder turn has nothing to wait for.
        finalSinceFinalize = !turns.endedTexts.isEmpty && turns.openTurnsAddNothing
        silenceAtFinalize = silence
        do {
            try await live.send(text: BicycleTranscriptionClientEvent.turnFinalize.json)
        } catch {
            if finalizeOperationID == operationID { clearFinalize() }
            socketDied(epoch: liveEpoch, reason: error.localizedDescription)
            return false
        }
        guard liveEpoch == epoch, generation == transcriptGeneration,
              finalizeOperationID == operationID else { return false }
        // The response budget starts after the send; earlier silence is for turn detection only.
        finalizeSentAt = ContinuousClock.now
        trace("asr finalize sent op=\(operationID.uuidString)")
        log("finalize sent op=\(Self.shortID(operationID)) turns=\(Self.ids(finalizeTurns))"
            + " open=\(Self.ids(turns.openTurns.keys)) ended=\(Self.ids(turns.endedTurns))"
            + " audio_s=\(String(format: "%.2f", finalizeAudioEnd)) gen=\(transcriptGeneration) epoch=\(epoch)")
        return true
    }

    /// True when Flux ended a turn on . ? or ! with no finalize out; the app turn then ends without waiting for VAD silence.
    public func providerEndedTurn() async -> Bool {
        guard finalizeSentAt == nil, !turns.endedTexts.isEmpty, turns.openTurnsAddNothing else { return false }
        let text = turns.endedTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = text.last else { return false }
        return ".?!".contains(last)
    }

    // MARK: Diagnostic log (always on)

    /// Not gated by CANVAS_TRACE: finds words spoken over Bicycle's own speech that never reach a turn.
    private func log(_ message: String) {
        Trace.line("asr ws " + message)
    }

    static func snippet(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return "\"" + flat.prefix(40) + (flat.count > 40 ? "…" : "") + "\""
    }

    static func ids<S: Sequence>(_ turns: S) -> String where S.Element == Int {
        "[" + turns.sorted().map(String.init).joined(separator: ",") + "]"
    }

    static func shortID(_ id: UUID) -> String { String(id.uuidString.prefix(8)) }

    private func shouldLog(event: FluxTurnEvent, turn: Int, chars: Int) -> Bool {
        let now = ContinuousClock.now
        if event == .update, let last = lastEventLog[turn],
           last.chars == chars || now - last.at < .milliseconds(200) {
            return false
        }
        lastEventLog[turn] = (chars, now)
        return true
    }

    private func clearFinalize() {
        finalizeSentAt = nil
        finalizeOperationID = nil
        finalSinceFinalize = false
        silenceAtFinalize = nil
        finalizeTurns = []
        finalizeAudioEnd = 0
    }

    /// A timeout commits the provisional text and seals its Flux turns so a late revision cannot leak into the next request.
    public func confirmTranscript() async throws -> String {
        if let sentAt = finalizeSentAt, let operationID = finalizeOperationID {
            let generation = transcriptGeneration
            let liveEpoch = epoch
            // Cancellation must not leave finalize latched or let late words enter the next request.
            defer {
                if generation == transcriptGeneration, finalizeOperationID == operationID {
                    // Seal only turns whose words this confirm used; an empty placeholder turn holds the person's next utterance.
                    let sealed = turns.sealableTurns
                    let kept = Set(turns.openTurns.keys).union(finalizeTurns).subtracting(sealed)
                    log("seal turns=\(Self.ids(sealed)) reason=confirm_after_finalize"
                        + " kept_empty=\(Self.ids(kept))"
                        + " op=\(Self.shortID(operationID)) gen=\(transcriptGeneration)->\(transcriptGeneration + 1)")
                    turns.reset()
                    clearFinalize()
                    transcriptGeneration += 1
                }
            }
            // No words: Flux ignores turn.finalize, so waiting always times out. Later words land in an unsealed turn.
            let awaitingWords = currentText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let wait = awaitingWords ? Duration.zero : finalSilence
            let deadline = sentAt + wait
            while socket != nil, !finalSinceFinalize, ContinuousClock.now < deadline,
                  generation == transcriptGeneration, finalizeOperationID == operationID, epoch == liveEpoch {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
            guard generation == transcriptGeneration, finalizeOperationID == operationID else {
                throw CancellationError()
            }
            try Task.checkCancellation()
            guard epoch == liveEpoch else {
                throw Failure(message: "Bicycle Cloud speech recognition lost its connection before the final transcript")
            }
            let gotFinal = finalSinceFinalize
            let text = currentText()
            let source = gotFinal ? "final" : (awaitingWords ? "no_words" : "provisional_timeout")
            let counted = silenceAtFinalize.map { Int(($0 * 1_000).rounded()) } ?? 0
            trace("asr final op=\(operationID.uuidString) post_finalize_budget=\(wait)"
                  + " vad_silence_ms=\(counted) source=\(source)"
                  + " text_chars=\(text.count) empty_partial=\(awaitingWords)")
            log("confirm op=\(Self.shortID(operationID)) source=\(source)"
                + " text_chars=\(text.count) text=\(Self.snippet(text)) empty_partial=\(awaitingWords)"
                + " vad_silence_ms=\(counted) budget=\(wait)")
            // An empty turn keeps the socket: later words are the next utterance.
            return text
        }
        let started = ContinuousClock.now
        let deadline = started + confirmBudget
        while socket != nil,
              audioCoveredTo + Self.coverageTolerance < secondsSent,
              ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        let waited = ContinuousClock.now - started
        let milliseconds = Int(Double(waited.components.seconds) * 1_000
            + Double(waited.components.attoseconds) / 1e15)
        let covered = audioCoveredTo + Self.coverageTolerance >= secondsSent
        trace("bicycle confirm waited \(milliseconds) ms"
              + (covered ? "" : String(format: " — not covered (%.2f s of %.2f s)",
                                       audioCoveredTo, secondsSent)))
        let text = currentText()
        log("confirm source=\(covered ? "covered" : "coverage_timeout") waited_ms=\(milliseconds)"
            + " text_chars=\(text.count) text=\(Self.snippet(text))")
        return commitConfirmed(text)
    }

    private func commitConfirmed(_ text: String) -> String {
        if !turns.endedTurns.isEmpty {
            log("seal turns=\(Self.ids(turns.endedTurns)) reason=confirm_commit open=\(Self.ids(turns.openTurns.keys))")
        }
        turns.commitConfirmed()
        return text
    }

    public func reset() async {
        let sealed = turns.sealableTurns
        log("seal turns=\(Self.ids(sealed)) reason=reset"
            + " kept_empty=\(Self.ids(Set(turns.openTurns.keys).subtracting(sealed)))"
            + " dropped_text=\(Self.snippet(currentText()))"
            + " gen=\(transcriptGeneration)->\(transcriptGeneration + 1)")
        turns.reset()
        transcriptGeneration += 1
        clearFinalize()
    }

    public func close() async {
        connecting?.cancel()
        guard let live = socket else {
            receiveTask?.cancel()
            receiveTask = nil
            return
        }
        try? await live.send(text: BicycleTranscriptionClientEvent.sessionEnd.json)
        let deadline = ContinuousClock.now + .seconds(1)
        while !sessionDone, socket != nil, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        epoch += 1
        socket = nil
        live.close(normally: true)
        receiveTask?.cancel()
        receiveTask = nil
        trace("bicycle asr socket closed")
        log("socket closed reason=session_end done=\(sessionDone) audio_s=\(String(format: "%.1f", secondsSent))")
    }

    // MARK: Connecting

    private func ensureConnected() async throws {
        if socket != nil { return }
        if let connecting { return try await connecting.value }
        let task = Task { try await self.connect() }
        connecting = task
        defer { connecting = nil }
        do {
            try await task.value
        } catch {
            lastConnectFailure = ContinuousClock.now
            throw error
        }
    }

    private func connect() async throws {
        ModelTrace.choice(purpose: "asr", provider: "saral", model: "saral-asr",
                          host: URL(string: FastMode.baseURL)?.host, route: Self.subprotocol)
        let started = ContinuousClock.now
        guard let newSocket = opener.openTranscriptionSocket() else {
            trace("bicycle asr socket unavailable — no endpoint configured")
            throw Failure(message: "Bicycle Cloud speech recognition has no endpoint configured")
        }
        let model: String
        do {
            model = try await Self.handshake(newSocket, keyterms: keyterms, budget: handshakeBudget)
        } catch {
            newSocket.close(normally: false)
            trace("bicycle asr socket failed to open — \(error.localizedDescription)")
            log("socket open_failed reason=\(Self.snippet(error.localizedDescription))")
            throw Failure(message: "Bicycle Cloud speech recognition could not start: "
                          + error.localizedDescription)
        }
        adopt(newSocket)
        let elapsed = ContinuousClock.now - started
        log("socket opened model=\(model) epoch=\(epoch) ms=\(Int(elapsed / .milliseconds(1)))")
        trace("bicycle asr socket opened in \(elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000) ms — model \(model)")
    }

    private struct HandshakeFailed: Error, LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The deadline closes the socket because `receive()` is not cancellable.
    private static func handshake(
        _ socket: any BicycleTranscriptionSocket, keyterms: [String]?, budget: Duration
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await awaitEvent(socket) { event in
                    if case .sessionCreated = event { return "" }
                    return nil
                }
                try await socket.send(text: BicycleTranscriptionClientEvent
                    .sessionStart(keyterms: keyterms).json)
                return try await awaitEvent(socket) { event in
                    if case let .sessionConfigured(model, _) = event { return model }
                    return nil
                }
            }
            group.addTask {
                try await Task.sleep(for: budget)
                socket.close(normally: false)
                throw HandshakeFailed(message: "no session.configured within \(budget)")
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw HandshakeFailed(message: "the handshake produced nothing")
            }
            return first
        }
    }

    private static func awaitEvent(
        _ socket: any BicycleTranscriptionSocket,
        _ match: @Sendable (BicycleTranscriptionServerEvent) -> String?
    ) async throws -> String {
        while true {
            guard case let .text(text) = try await socket.receive() else { continue }
            let event = BicycleTranscriptionServerEvent.decode(text)
            if case let .failure(message) = event { throw HandshakeFailed(message: message) }
            if let value = match(event) { return value }
        }
    }

    /// Text of turns still open on the old socket is kept as heard: that socket will never end them.
    private func adopt(_ newSocket: any BicycleTranscriptionSocket) {
        let kept = turns.adoptNewConnection()
        if !kept.isEmpty {
            log("socket adopt kept_text=\(Self.snippet(kept))")
        }
        loggedIgnoredTurn = nil
        lastEventLog = [:]
        secondsSent = 0
        audioCoveredTo = 0
        sessionDone = false
        MicChainDiag.note("asr=bicycle-cloud ws \(Self.subprotocol) linear16 16kHz, one binary send per 256 ms chunk")
        MicChainDiag.socketReset()
        epoch += 1
        socket = newSocket
        receiveTask?.cancel()
        let liveEpoch = epoch
        receiveTask = Task { [weak self] in
            while !Task.isCancelled {
                let message: BicycleSocketMessage
                do {
                    message = try await newSocket.receive()
                } catch {
                    await self?.socketDied(epoch: liveEpoch, reason: error.localizedDescription)
                    return
                }
                guard let self else { return }
                guard await self.handle(message, epoch: liveEpoch) else { return }
            }
        }
    }

    private func socketDied(epoch deadEpoch: Int, reason: String) {
        guard deadEpoch == epoch, let dead = socket else { return }
        socket = nil
        epoch += 1
        dead.close(normally: false)
        trace("bicycle asr socket lost — \(reason)")
        log("socket retired reason=\(Self.snippet(reason)) open=\(Self.ids(turns.openTurns.keys))"
            + " epoch=\(deadEpoch)->\(epoch)")
    }

    // MARK: Receiving

    private func handle(_ message: BicycleSocketMessage, epoch messageEpoch: Int) -> Bool {
        guard messageEpoch == epoch else {
            if case let .text(raw) = message,
               case let .transcript(turn, event, text, _) = BicycleTranscriptionServerEvent.decode(raw) {
                log("event=\(event.rawValue) turn=\(turn) chars=\(text.count) text=\(Self.snippet(text))"
                    + " action=dropped_stale_epoch msg_epoch=\(messageEpoch) epoch=\(epoch)")
            }
            return false
        }
        guard case let .text(text) = message else { return true }
        switch BicycleTranscriptionServerEvent.decode(text) {
        case let .transcript(turn, event, text, audioEnd):
            apply(turn: turn, event: event, text: text, audioEnd: audioEnd)
        case .sessionDone:
            sessionDone = true
            log("session done epoch=\(epoch)")
        case let .failure(message):
            log("server error=\(Self.snippet(message)) epoch=\(epoch)")
            socketDied(epoch: messageEpoch, reason: message)
            return false
        case let .other(raw):
            log("event=other raw=\(Self.snippet(raw))")
        case .sessionCreated, .sessionConfigured:
            break
        }
        return true
    }

    private func apply(turn: Int, event: FluxTurnEvent, text: String, audioEnd: Double?) {
        if let audioEnd {
            audioCoveredTo = max(audioCoveredTo, audioEnd)
            MicChainDiag.fluxAudioEnd(audioEnd)
        }
        MicChainDiag.event(event == .endOfTurn ? "asr_final" : "asr_partial", [
            ("event", event.rawValue), ("turn", String(turn)), ("text", text),
            ("audio_end_s", audioEnd.map { String(format: "%.2f", $0) } ?? "none"),
            ("sent_s", String(format: "%.2f", secondsSent)),
        ])
        let logged = shouldLog(event: event, turn: turn, chars: text.count)
        func note(_ action: String) {
            guard logged else { return }
            log("event=\(event.rawValue) turn=\(turn) chars=\(text.count) text=\(Self.snippet(text))"
                + " action=\(action) open=\(Self.ids(turns.openTurns.keys)) finalize_pending=\(finalizeSentAt != nil)"
                + " gen=\(transcriptGeneration) epoch=\(epoch)"
                + (audioEnd.map { String(format: " audio_end_s=%.2f", $0) } ?? ""))
        }
        // Sealed for this socket epoch even if the provider repeats or revises its EndOfTurn.
        switch turns.apply(turn: turn, event: event.transcriptEvent, text: text) {
        case .sealed:
            // Logged once per turn: words for a sealed turn are dropped.
            if !text.isEmpty, loggedIgnoredTurn != turn {
                loggedIgnoredTurn = turn
                trace("asr words dropped: flux turn \(turn) was sealed event=\(event) text_chars=\(text.count)")
            }
            note("ignored_sealed_turn")
        case let .ended(piece):
            if finalizeSentAt != nil,
               (finalizeTurns.contains(turn) && finalizeTurns.allSatisfy { turns.openTurns[$0] == nil })
                || (audioEnd.map { $0 + Self.coverageTolerance >= finalizeAudioEnd } == true) {
                finalSinceFinalize = true
            }
            lastEventLog[turn] = nil
            note(piece.isEmpty ? "ended_no_new_words" : "ended_kept_\(piece.count)_chars"
                 + (finalSinceFinalize ? "_final" : ""))
        case .keptPrevious:
            // Sarvam can restate StartOfTurn with no text mid-turn; keep the earlier partial.
            note("kept_previous_text")
        case .open:
            note("accepted_open")
        }
    }

    // MARK: Text

    private func currentText() -> String { turns.currentText }

    // MARK: Audio

    /// 16 kHz mono s16le; other rates are resampled linearly.
    static func linear16(from audio: CapturedAudio) -> Data {
        let samples = resampled(audio.samples, from: audio.sampleRate)
        var data = Data(count: samples.count * 2)
        data.withUnsafeMutableBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for (index, sample) in samples.enumerated() {
                let clamped = sample.isNaN ? 0 : max(-1, min(1, sample))
                let bits = UInt16(bitPattern: Int16((clamped * 32_767).rounded()))
                bytes[index * 2] = UInt8(bits & 0xFF)
                bytes[index * 2 + 1] = UInt8(bits >> 8)
            }
        }
        return data
    }

    static func resampled(_ samples: [Float], from rate: Double) -> [Float] {
        guard rate > 0, rate != sampleRate, !samples.isEmpty else { return samples }
        let ratio = rate / sampleRate
        let count = Int((Double(samples.count) / ratio).rounded())
        var out = [Float]()
        out.reserveCapacity(count)
        for index in 0..<count {
            let position = Double(index) * ratio
            let lower = min(Int(position), samples.count - 1)
            let upper = min(lower + 1, samples.count - 1)
            let fraction = Float(position - Double(lower))
            out.append(samples[lower] + (samples[upper] - samples[lower]) * fraction)
        }
        return out
    }
}
