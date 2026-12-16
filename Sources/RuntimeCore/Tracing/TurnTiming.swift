import Foundation

/// One `turn timing` line per spoken turn, read by `scripts/turn-timing.py`. Unseen values are
/// written `unknown`. Every time is tied to one turn by its operation id.
public struct TurnTiming: Sendable {
    /// `unknown` until `TraceProcessor.recordPlan(_:operationID:)`.
    public enum Plan: String, Sendable {
        case speculative, pause, final, app, unknown
    }

    /// A turn without the laser writes no `laser=` field.
    public enum LaserMode: String, Sendable {
        case text, image
    }

    public enum Event: Sendable {
        case stopped(silenceSeconds: TimeInterval?)
        case final(operationID: UUID, stoppedAt: TimeInterval)
        case replyStarted(turnID: UUID?)
        case firstToken(turnID: UUID)
        case ttsStarted
        case audio
        case ttsStopped
        case plan(Plan, operationID: UUID)
        case interrupted
        /// Mean milliseconds per chunk and mean delay added to each chunk.
        case isolation(meanMs: Double, addedDelayMs: Double)
        case laser(LaserMode)
    }

    /// The clock `ASRProcessor` stamps with and `TraceProcessor` reads.
    public static let now: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private struct Turn {
        var stop: TimeInterval
        let silenceSeconds: TimeInterval?
        var operationID: UUID?
        var final: TimeInterval?
        var token: TimeInterval?
        var tts: TimeInterval?
        var audio: TimeInterval?
        var plan: Plan = .unknown
        var isolationMs: Int?
        var isolationDelayMs: Int?
        var laser: LaserMode?
    }

    /// Each stop writes the one before it.
    private var open: Turn?
    private var replyTurn: UUID?
    private var speakingTurn: UUID?

    public init() {}

    /// `line` is the one place the text format is written.
    public struct Record: Sendable, Equatable {
        /// The raw value is the line's `end=`.
        public enum End: String, Sendable, Equatable, CaseIterable {
            case audio
            case replyEnd = "reply_end"
            case interrupted, superseded
            case noFinal = "no_final"
        }

        public let operationID: UUID?
        public let silenceMs: Int?
        public let stopToFinalMs: Int?
        public let finalToTokenMs: Int?
        public let tokenToAudioMs: Int?
        public let stopToAudioMs: Int?
        public let stopToTTSMs: Int?
        /// `nil` while the plan is `unknown`.
        public let plan: String?
        public let end: End
        /// Nil when isolation did not run.
        public let isolationMs: Int?
        /// Nil when isolation did not run.
        public let isolationDelayMs: Int?
        public let laser: String?

        public init(
            operationID: UUID?, silenceMs: Int?, stopToFinalMs: Int?, finalToTokenMs: Int?,
            tokenToAudioMs: Int?, stopToAudioMs: Int?, stopToTTSMs: Int?, plan: String?, end: End,
            isolationMs: Int? = nil, isolationDelayMs: Int? = nil, laser: String? = nil
        ) {
            self.laser = laser
            self.isolationMs = isolationMs
            self.isolationDelayMs = isolationDelayMs
            self.operationID = operationID
            self.silenceMs = silenceMs
            self.stopToFinalMs = stopToFinalMs
            self.finalToTokenMs = finalToTokenMs
            self.tokenToAudioMs = tokenToAudioMs
            self.stopToAudioMs = stopToAudioMs
            self.stopToTTSMs = stopToTTSMs
            self.plan = plan
            self.end = end
        }

        public var line: String {
            func ms(_ value: Int?) -> String { value.map(String.init) ?? "unknown" }
            return "turn timing op=\(operationID?.uuidString ?? "none")"
                + " silence=\(ms(silenceMs))"
                + " stop_to_final=\(ms(stopToFinalMs))"
                + " final_to_token=\(ms(finalToTokenMs))"
                + " token_to_audio=\(ms(tokenToAudioMs))"
                + " stop_to_audio=\(ms(stopToAudioMs))"
                + " stop_to_tts=\(ms(stopToTTSMs))"
                + " plan=\(plan ?? Plan.unknown.rawValue)"
                + " end=\(end.rawValue)"
                + (isolationMs.map { " isolation_ms=\($0)" } ?? "")
                + (isolationDelayMs.map { " isolation_delay_ms=\($0)" } ?? "")
                + (laser.map { " laser=\($0)" } ?? "")
        }
    }

    @discardableResult
    public mutating func record(_ event: Event, at time: TimeInterval) -> [String] {
        records(event, at: time).map(\.line)
    }

    @discardableResult
    public mutating func records(_ event: Event, at time: TimeInterval) -> [Record] {
        switch event {
        case let .stopped(silence):
            // No final: an empty transcript, or a turn the ASR dropped.
            var records: [Record] = []
            if let turn = open { records.append(write(turn, end: turn.operationID == nil ? .noFinal : .superseded)) }
            open = Turn(stop: time, silenceSeconds: silence)
            return records

        case let .final(operationID, stoppedAt):
            guard open != nil, open?.operationID == nil else { return [] }
            open?.operationID = operationID
            open?.stop = stoppedAt
            open?.final = time

        case let .replyStarted(turnID):
            replyTurn = turnID

        case let .firstToken(turnID):
            guard isOpen(turnID), open?.token == nil else { return [] }
            open?.token = time

        case let .plan(plan, operationID):
            guard isOpen(operationID) else { return [] }
            open?.plan = plan

        case .ttsStarted:
            speakingTurn = replyTurn
            guard isOpen(speakingTurn), open?.tts == nil else { return [] }
            open?.tts = time

        case .audio:
            guard isOpen(speakingTurn), var turn = open, turn.tts != nil else { return [] }
            turn.audio = time
            return [write(turn, end: .audio)]

        case .ttsStopped:
            defer { speakingTurn = nil }
            guard isOpen(speakingTurn), let turn = open, turn.tts != nil else { return [] }
            return [write(turn, end: .replyEnd)]

        case let .isolation(meanMs, addedDelayMs):
            open?.isolationMs = Int(meanMs.rounded())
            open?.isolationDelayMs = Int(addedDelayMs.rounded())

        case let .laser(mode):
            open?.laser = mode

        case .interrupted:
            replyTurn = nil
            speakingTurn = nil
            guard let turn = open else { return [] }
            return [write(turn, end: .interrupted)]
        }
        return []
    }

    private func isOpen(_ operationID: UUID?) -> Bool {
        operationID != nil && open?.operationID == operationID
    }

    private mutating func write(_ turn: Turn, end: Record.End) -> Record {
        open = nil
        func ms(_ from: TimeInterval?, _ to: TimeInterval?) -> Int? {
            guard let from, let to else { return nil }
            return Int(((to - from) * 1_000).rounded())
        }
        return Record(
            operationID: turn.operationID,
            silenceMs: ms(0, turn.silenceSeconds),
            stopToFinalMs: ms(turn.stop, turn.final),
            finalToTokenMs: ms(turn.final, turn.token),
            tokenToAudioMs: ms(turn.token, turn.audio),
            stopToAudioMs: ms(turn.stop, turn.audio),
            stopToTTSMs: ms(turn.stop, turn.tts),
            plan: turn.plan == .unknown ? nil : turn.plan.rawValue,
            end: end,
            isolationMs: turn.isolationMs,
            isolationDelayMs: turn.isolationDelayMs,
            laser: turn.laser?.rawValue)
    }
}

/// Set by `VoicePipelineFactory.readTurnContext`; `TraceProcessor` files it on the open turn.
public enum LaserTurnMode {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var pending: TurnTiming.LaserMode?

    public static func note(_ mode: TurnTiming.LaserMode?) {
        lock.lock()
        pending = mode
        lock.unlock()
    }

    public static func take() -> TurnTiming.LaserMode? {
        lock.lock(); defer { lock.unlock() }
        let mode = pending
        pending = nil
        return mode
    }
}
