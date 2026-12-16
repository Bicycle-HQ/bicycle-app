import Foundation
import Base

/// Marks happen synchronously against `currentTrace`, which only a `UserStoppedSpeakingFrame`
/// replaces, so no mark lands on the wrong turn. Sits at the tail.
public actor TraceProcessor: FrameProcessor, AudioPathReader {
    public nonisolated var readsVoiceActivity: Bool { true }

    private let clock: @Sendable () -> TimeInterval
    private var modelTraceID: String?
    private var observedSequence = 0
    private var observedTurn = 0

    /// Never serializes PCM or opaque objects; the sequence identifies an observation, not a global frame.
    public nonisolated static func semanticPayload(_ value: Any) -> Any {
        ModelTrace.semanticPayload(value)
    }

    private func record(_ frame: any Frame) {
        guard ModelTrace.enabled else { return }
        // Audio chunks are high frequency; models log their aggregate input instead.
        guard !(frame is AudioFrame) else { return }
        if modelTraceID == nil {
            modelTraceID = ModelTrace.start(component: "pipeline.tail", input: ["observer": "TraceProcessor"])
        }
        guard let id = modelTraceID else { return }
        if frame is UserStartedSpeakingFrame || (frame as? UserTurnFrame).map({ $0.source != .speech }) == true { observedTurn += 1 }
        observedSequence += 1
        ModelTrace.event(id, stage: "frame.observed", data: [
            "observationSequence": observedSequence, "observedTurn": observedTurn,
            "frameType": String(describing: type(of: frame)),
            "payload": Self.semanticPayload(frame)
        ])
        if frame is StopFrame {
            ModelTrace.finish(id)
            modelTraceID = nil
        }
    }

    /// Replaced, never mutated, so a mark for turn N+1 cannot land on turn N's trace.
    private var currentTrace: TurnTrace?

    /// A barge-in candidate outside the TTS window is not a candidate.
    private var isSpeaking = false

    /// One candidate window per run of voice activity; reset with `currentTrace`.
    private var hasSeenBargeInCandidate = false

    /// Unchanged by a turn that completes without an interruption.
    public private(set) var lastBargeInDelayMilliseconds: Int?

    /// Separate from `currentTrace`: the trace outlives the turn so `currentSummary` can be read after an interruption.
    private var hasOpenTurn = false

    /// Held here because `.speaking`, `.listening` and `.thinking` emitted during a confirmation would otherwise clear the prompt.
    private var pendingConfirmation: ConfirmationPrompt?

    /// Monotonic, and the same clock `ASRProcessor` stamps the final transcript with.
    private var timing = TurnTiming()
    private var lastPlannedTurn: UUID?
    /// From `LLMResponseStartFrame`; the turn ledger's `speech` part.
    private var replyTurn: UUID?
    private var speechTurn: UUID?
    private let timingClock: @Sendable () -> TimeInterval
    private let log: @Sendable (String) -> Void
    /// Called once per completed turn, right after its line is logged.
    private let onTurn: (@Sendable (TurnTiming.Record, _ bargeInDelayMs: Int?) -> Void)?

    public init(
        clock: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 },
        timingClock: @escaping @Sendable () -> TimeInterval = TurnTiming.now,
        log: @escaping @Sendable (String) -> Void = { Trace.line($0) },
        onTurn: (@Sendable (TurnTiming.Record, _ bargeInDelayMs: Int?) -> Void)? = nil
    ) {
        self.clock = clock
        self.timingClock = timingClock
        self.log = log
        self.onTurn = onTurn
    }

    /// Fed by the first `TurnPlanFrame` of each turn.
    public func recordPlan(_ source: TurnTiming.Plan, operationID: UUID) {
        time(.plan(source, operationID: operationID))
    }

    private func time(_ event: TurnTiming.Event, at stamp: TimeInterval? = nil, bargeInDelayMs: Int? = nil) {
        // A laser turn's mode is filed on the open turn before this event can close it.
        var stops = false
        if case .stopped = event { stops = true }
        if !stops, let mode = LaserTurnMode.take() {
            timing.records(.laser(mode), at: stamp ?? timingClock())
        }
        defer {
            if stops, let mode = LaserTurnMode.take() {
                timing.records(.laser(mode), at: stamp ?? timingClock())
            }
        }
        for record in timing.records(event, at: stamp ?? timingClock()) {
            log(record.line)
            onTurn?(record, bargeInDelayMs)
        }
    }

    /// `nil` before any turn has opened.
    public var currentSummary: String? { currentTrace?.summary }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        record(frame)
        switch frame {
        case is StartFrame:
            await push(StateFrame(state: .listening))

        case let stopped as UserStoppedSpeakingFrame:
            time(.stopped(silenceSeconds: stopped.silenceSeconds))
            if let isolation = IsolationClock.take() {
                time(.isolation(meanMs: isolation.meanIsolationMs, addedDelayMs: isolation.meanAddedDelayMs))
            }
            // A fresh trace, never reused: later marks for this turn can only land here.
            let trace = TurnTrace(clock: clock)
            currentTrace = trace
            isSpeaking = false
            hasSeenBargeInCandidate = false
            hasOpenTurn = true
            trace.mark(.endOfUtterance)
            // During a confirmation this is the answer; `.thinking` would clear the prompt while the answer is read.
            await push(StateFrame(state: pendingConfirmation.map { .confirming($0) } ?? .thinking))

        case is TranscriptionFrame:
            currentTrace?.mark(.transcriptFinal)

        case let stamp as FinalTranscriptTimeFrame:
            // The ASR's own times reach here ahead of the reply; the transcript itself does not.
            time(.final(operationID: stamp.operationID, stoppedAt: stamp.stoppedAt), at: stamp.at)

        case let start as LLMResponseStartFrame:
            time(.replyStarted(turnID: start.turnID))
            if let turn = start.turnID { replyTurn = turn }

        case let token as ReplyFirstTokenFrame:
            time(.firstToken(turnID: token.turnID))

        case let planned as TurnPlanFrame:
            // The first plan of a turn is its source; a later version only revises it.
            if let turn = planned.turnID, turn != lastPlannedTurn, !planned.held {
                lastPlannedTurn = turn
                recordPlan(TurnTiming.Plan(planned.plan.source), operationID: turn)
            }

        case is SpeechStartedFrame:
            time(.audio)
            TurnLedger.mark(speechTurn, "speech", .firstOutput, fields: ["event": "first_sample"])

        case let turn as UserTurnFrame where turn.source == .speech:
            // An anchored turn arrives as a `UserTurnFrame`, so it is marked here too.
            currentTrace?.mark(.transcriptFinal)

        case is LLMTextFrame:
            currentTrace?.mark(.modelFirstToken)

        case let request as ConfirmationRequestFrame:
            // The only producer of `.confirming(_)`.
            pendingConfirmation = ConfirmationPrompt(brief: request.brief, understood: request.understood)
            await push(StateFrame(state: .confirming(pendingConfirmation!)))

        case is TTSStartedFrame:
            time(.ttsStarted)
            if let turn = replyTurn {
                speechTurn = turn
                TurnLedger.mark(turn, "speech", .started)
            }
            currentTrace?.mark(.firstAudio)
            isSpeaking = true
            // While a confirmation is open the prompt outranks the chip.
            await push(StateFrame(state: pendingConfirmation.map { .confirming($0) } ?? .speaking))

        case let activity as VoiceActivityFrame:
            // The first candidate: when suspicion was raised, not confirmed.
            if isSpeaking, activity.isAboveThreshold, !hasSeenBargeInCandidate {
                hasSeenBargeInCandidate = true
                currentTrace?.mark(.bargeInHeard)
            }

        case is TTSStoppedFrame:
            time(.ttsStopped)
            if let turn = speechTurn {
                TurnLedger.mark(turn, "speech", .done)
                TurnLedger.end(turn)
                speechTurn = nil
            }
            isSpeaking = false
            await push(StateFrame(state: pendingConfirmation.map { .confirming($0) } ?? .listening))

        case is ErrorFrame:
            TurnLedger.hideGeneration(operationID: replyTurn, reason: "pipeline_failed")

        case let outcome as OutcomeFrame:
            switch outcome.outcome {
            case .failed, .abandoned:
                TurnLedger.hideGeneration(operationID: outcome.turn, reason: "turn_failed_or_cancelled")
            default: break
            }
            // A terminal outcome closes the turn, so a later barge-in cannot mint a second one (I4).
            hasOpenTurn = false
            // An outcome is the only way a confirmation ends, so the prompt must come down by saying so.
            if pendingConfirmation != nil {
                pendingConfirmation = nil
                await push(StateFrame(state: .listening))
            }

        default:
            break
        }
        // A tail observer, not a filter: every frame is forwarded.
        return .pass
    }

    /// Runs after the interruption is forwarded, so the `.abandoned` outcome carries the new epoch and is not refused one hop later.
    public func interrupted(push: Push) async {
        TurnLedger.hideGeneration(operationID: replyTurn, reason: "interrupted")
        // Read before the clear, and before the only `await` below.
        let interruptedTrace = currentTrace

        if let trace = interruptedTrace {
            trace.mark(.bargeIn)
            lastBargeInDelayMilliseconds = trace.bargeInDelayMilliseconds
        }
        // After the barge-in mark, so telemetry gets this cut's delay.
        time(.interrupted, bargeInDelayMs: interruptedTrace?.bargeInDelayMilliseconds)
        if let turn = speechTurn {
            TurnLedger.mark(turn, "speech", .cancelled, reason: "interrupted")
            TurnLedger.end(turn)
            speechTurn = nil
        }
        isSpeaking = false
        hasSeenBargeInCandidate = false
        // `ConfirmationGate` discards the held brief on every interruption.
        pendingConfirmation = nil

        // I4: only a started turn gets an outcome, once; `OutcomeGate` at the tail is the other half.
        guard hasOpenTurn else { return }
        hasOpenTurn = false
        // The person's own doing, so nothing is said or shown about it.
        await push(OutcomeFrame(outcome: .abandoned(.bargeIn)))
    }

    public func interrupted(reason: InterruptionReason, push: Push) async {
        if ModelTrace.enabled, let id = modelTraceID {
            ModelTrace.event(id, stage: "pipeline.interrupted", data: ["reason": String(describing: reason), "observedTurn": observedTurn])
        }
        await interrupted(push: push)
        // A Stop press is not speech, so the cut itself says Canvas is listening.
        if reason == .replyCut {
            await push(StateFrame(state: .listening))
        }
    }
}

extension TurnTiming.Plan {
    init(_ source: Decide.PlanSource) {
        switch source {
        case .pause: self = .pause
        case .final, .recall: self = .final
        case .app: self = .app
        case .event: self = .unknown
        }
    }
}
