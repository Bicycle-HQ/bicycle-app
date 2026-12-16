import Foundation
import Base

/// Decides barge-in in one place, between VAD and ASR, where both the partials and the upstream TTS
/// frames arrive. Consumes nothing; raises interruptions to the `Pipeline`. Only a meaningful ASR
/// partial interrupts, and only while the VAD recently heard someone.
public actor InterruptionController: FrameProcessor {
    /// Only `admit(partial:)` is used; the energy route is deliberately unused.
    private var gate: BargeInGate

    /// Cleared when a barge-in fires, so the gate cannot fire twice on one reply while `TTSStoppedFrame` is late.
    private var armed = false

    /// An announcement is playing; re-checked on every partial, since no frame says when it ends.
    private var armedBySpeechQueue = false

    /// Zero means the microphone hears nobody, so a partial did not come from the person.
    private var voiceRecency = 0

    /// The latest `VoiceActivityFrame` was above threshold.
    private var hearingNow = false

    /// The ASR lags the VAD, so an interjection's words can arrive a chunk after the voice stopped.
    private static let voiceRecencyChunks = 2

    /// Cleared on re-arm and on `interrupted(push:)`, so a wordless barge-in reports "" rather than stale words.
    private(set) var candidateText = ""

    /// Captured before the push: `interrupted(push:)` runs inside it and clears `candidateText`.
    public private(set) var lastBargeInText: String = ""

    public init(gate: BargeInGate = BargeInGate()) {
        self.gate = gate
    }

    /// For hosts outside the pipeline (a narrated loop island) that must stop their own playback.
    public func setOnBargeIn(_ handler: (@Sendable () -> Void)?) {
        onBargeIn = handler
    }

    private var onBargeIn: (@Sendable () -> Void)?

    /// Announcements never send `TTSStartedFrame`; this lets the person talk over them.
    /// Synchronous: read on every partial on the audio path.
    public func setSpeechPlaying(_ probe: (@Sendable () -> Bool)?) {
        speechPlaying = probe
    }

    /// The echo verdict (`RecentSpeech.verdict`); synchronous for `setSpeechPlaying`'s reason.
    public func setOwnSpeech(_ probe: (@Sendable (String, Date?) -> OwnSpeechEcho.Verdict)?) {
        ownSpeech = probe
    }

    private var staleTracedOperation: UUID?

    private func traceStalePartial(_ interim: InterimTranscriptionFrame) {
        guard let operation = interim.operationID, operation != staleTracedOperation else { return }
        staleTracedOperation = operation
        let pending = replyPending?() ?? false
        Trace.line("bargein skipped stale partial op=\(operation.uuidString.prefix(8))"
                   + " reason=turn_already_final pending=\(pending) armed=\(armed) chars=\(interim.text.count)")
    }

    private static func traceOwnSpeechPartial(_ partial: String) {
        guard ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" else { return }
        let text = partial.replacingOccurrences(of: "\n", with: " ")
        FileHandle.standardError.write(Data("[canvas frame] own speech heard, not a barge-in partial=\"\(text)\"\n".utf8))
    }

    private var speechPlaying: (@Sendable () -> Bool)?

    /// A drained reply is over for the person: speech over it is a new turn, not a barge-in.
    public func setReplyDrained(_ probe: (@Sendable () -> Bool)?) {
        replyDrained = probe
    }

    private var replyDrained: (@Sendable () -> Bool)?
    private var drained: Bool { replyDrained?() ?? false }

    /// `TTSStoppedFrame` can arrive seconds after the audio stopped; speech in that gap is the next turn, not a barge-in.
    public func setReplyEnded(_ probe: (@Sendable () -> Bool)?) {
        replyEnded = probe
    }

    private var replyEnded: (@Sendable () -> Bool)?

    /// The last partial was unsure and held; the next one that is not echo fires.
    private var unsureHeld = false

    private var ownSpeech: (@Sendable (String, Date?) -> OwnSpeechEcho.Verdict)?
    private var replyPending: (@Sendable () -> Bool)?
    private var onSpeechOnset: (@Sendable () async -> Void)?

    /// Off the audio path: the handler writes to the history store. At most one waiting call; the call is idempotent.
    private var decodedSpeechCalls: AsyncStream<Void>.Continuation?
    private var decodedSpeechDrain: Task<Void, Never>?

    public func setOnDecodedSpeech(_ handler: (@Sendable () async -> Void)?) {
        decodedSpeechCalls?.finish()
        decodedSpeechDrain = nil
        decodedSpeechCalls = nil
        guard let handler else { return }
        let (calls, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        decodedSpeechCalls = continuation
        decodedSpeechDrain = Task {
            for await _ in calls { await handler() }
        }
    }

    deinit {
        decodedSpeechCalls?.finish()
    }

    public func setOnSpeechOnset(_ handler: (@Sendable () async -> Void)?) {
        onSpeechOnset = handler
    }

    /// Synchronous for `setSpeechPlaying`'s reason.
    public func setReplyPending(_ probe: (@Sendable () -> Bool)?) {
        replyPending = probe
    }

    /// A partial made only of the pending turn's words is those words arriving late, never a continuation.
    public func setPendingTranscript(_ probe: (@Sendable () -> String?)?) {
        pendingTranscript = probe
    }

    private var pendingTranscript: (@Sendable () -> String?)?

    static func repeats(_ heard: String, of pending: String?) -> Bool {
        guard let pending else { return false }
        func words(_ text: String) -> [String] {
            text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        }
        let said = words(heard)
        let answered = words(pending)
        guard !said.isEmpty, said.count <= answered.count else { return false }
        for start in 0...(answered.count - said.count) where Array(answered[start..<(start + said.count)]) == said {
            return true
        }
        return false
    }

    /// Called before the interruption is raised, so the person does not hear the pipeline-wide reset trip.
    public func setOnSilence(_ handler: (@Sendable () -> Void)?) {
        onSilence = handler
    }

    private var onSilence: (@Sendable () -> Void)?

    private var firstWordAt: Date?

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is UserStartedSpeakingFrame:
            await onSpeechOnset?()
            return .pass
        case is TTSStartedFrame:
            if !armed || armedBySpeechQueue { logArming("arm", source: "tts_started") }
            unsureHeld = false
            armed = true
            armedBySpeechQueue = false
            firstWordAt = nil
            gate.reset()
            // Activity heard before this reply is forgotten unless the mic hears someone now: the
            // reply has made no sound yet, so it cannot be its echo. The web sends activity only
            // with its events, so without this its barge-in partial reads as "no voice".
            voiceRecency = hearingNow ? Self.voiceRecencyChunks : 0
            candidateText = ""
            // Forwarded: `TraceProcessor` reads this frame to mark `.firstAudio` and emit `StateFrame(.speaking)`.
            return .pass

        case is TTSStoppedFrame:
            if armed { logArming("disarm", source: "tts_stopped") }
            armed = false
            armedBySpeechQueue = false
            return .pass

        case let activity as VoiceActivityFrame:
            // Energy alone never interrupts; it only ducks the reply so the recogniser can decode.
            hearingNow = activity.isAboveThreshold
            if activity.isAboveThreshold {
                voiceRecency = Self.voiceRecencyChunks
            } else if voiceRecency > 0 {
                voiceRecency -= 1
            }
            return .pass

        case is TurnResumedFrame:
            // Flux resumed a turn ended early: cancel the pending reply; the history merges the sentence.
            await onSpeechOnset?()
            let pending = replyPending?() ?? false
            let playing = isSpeechPlaying()
            guard pending, !drained else {
                traceDecision("", route: .pending, outcome: .unarmed, pending: pending, playing: playing)
                return .pass
            }
            traceDecision("", route: .pending, outcome: .fired, pending: pending, playing: playing)
            await handle(.bargeIn, text: nil, push: push)
            return .pass

        case let interim as InterimTranscriptionFrame:
            // A partial of an already-final turn arrives late behind the audio queue; it must not cancel that turn's reply.
            if SealedSpeechTurns.isSealed(interim.operationID) {
                traceStalePartial(interim)
                return .pass
            }
            // All-echo is neither a barge-in nor speech.
            var heard = interim.text
            if let ownSpeech {
                let verdict = ownSpeech(interim.text, interim.startedAt)
                guard let words = verdict.personWords else {
                    unsureHeld = false
                    Self.traceOwnSpeechPartial(interim.text)
                    return .pass
                }
                // Unsure waits one partial: echo grows into a match, the person keeps not matching.
                if case .unsure = verdict, !unsureHeld {
                    unsureHeld = true
                    return .pass
                }
                unsureHeld = false
                heard = words
            }
            if voiceRecency > 0,
               !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                decodedSpeechCalls?.yield()
            }
            // The armed reply ended and its `TTSStoppedFrame` is still in flight: these words are the next turn.
            if armed, !armedBySpeechQueue, replyEnded?() == true {
                armed = false
                logArming("disarm", source: "reply_ended")
            }
            let pending = replyPending?() ?? false
            let playing = isSpeechPlaying()
            // A drained reply has been heard: words now are the next turn, not a barge-in.
            if pending, !drained, voiceRecency > 0 || !playing,
               BargeInGate.isMeaningfulPartial(heard),
               !Self.repeats(heard, of: pendingTranscript?()) {
                traceDecision(heard, route: .pending, outcome: .fired, pending: pending, playing: playing)
                // Same bar as the armed gate. With nothing playing, words alone suffice: there is no echo to decode.
                await handle(.bargeIn, text: heard, push: push)
                return .pass
            }
            if !armed || armedBySpeechQueue { refreshSpeechQueueArming() }
            guard armed, !drained else {
                // Nothing playing: not a barge-in candidate.
                if pending || playing {
                    traceDecision(heard, route: .none, outcome: .unarmed, pending: pending, playing: playing)
                }
                return .pass
            }
            guard voiceRecency > 0 else {
                traceDecision(heard, route: .armed, outcome: .noVoice, pending: pending, playing: playing)
                // The microphone heard nobody: a stale decoder tail or hallucination; the gate is not told.
                return .pass
            }
            let signal = gate.admit(partial: heard)
            traceDecision(heard, route: .armed, outcome: signal == .bargeIn ? .fired : .gateIgnored,
                          pending: pending, playing: playing)
            await handle(signal, text: heard, push: push)
            return .pass

        default:
            return .pass
        }
    }

    /// Re-arms only on the next `TTSStartedFrame`, so continued speech after a barge-in does not fire again.
    public func interrupted(push: Push) async {
        if armed { logArming("disarm", source: "interrupted") }
        armed = false
        armedBySpeechQueue = false
        firstWordAt = nil
        gate.reset()
        voiceRecency = 0
        candidateText = ""
    }

    private func isSpeechPlaying() -> Bool {
        guard !drained else { return false }
        return (armed && !armedBySpeechQueue) || (speechPlaying?() ?? false)
    }

    /// Voice recency is left alone: it has tracked the microphone all along.
    private func refreshSpeechQueueArming() {
        guard let speechPlaying else {
            if !loggedMissingProbe {
                loggedMissingProbe = true
                Trace.line("asr ws bargein speech_queue_probe=unset")
            }
            return
        }
        let playing = speechPlaying()
        if playing, !armed {
            armed = true
            armedBySpeechQueue = true
            gate.reset()
            candidateText = ""
            logArming("arm", source: "speech_queue")
        } else if !playing, armedBySpeechQueue {
            armed = false
            armedBySpeechQueue = false
            logArming("disarm", source: "speech_queue")
        }
    }

    private static let tracingDecisions = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
    private var decisionTrace = BargeInDecisionTrace()

    /// Written before `handle`, so a firing decision precedes its `barge-in stop` line.
    private func traceDecision(_ text: String, route: BargeInDecision.Route,
                               outcome: BargeInDecision.Outcome, pending: Bool, playing: Bool) {
        let decision = BargeInDecision(
            route: route, outcome: outcome, armed: armed, armedBySpeechQueue: armedBySpeechQueue,
            voiceRecency: voiceRecency, pending: pending, playing: playing, text: text)
        let now = ProcessInfo.processInfo.systemUptime
        let line = decisionTrace.line(for: decision, now: now)
        if outcome == .fired {
            MicChainDiag.event("barge_in", [("route", "\(route)"), ("text", text)])
            firedDecision = (decision, decisionTrace.textAgeMilliseconds(now: now))
        }
        guard let line else { return }
        Trace.line("asr ws " + Self.shortened(line))
        guard Self.tracingDecisions else { return }
        FileHandle.standardError.write(Data("[canvas frame] \(line)\n".utf8))
    }

    private static func shortened(_ line: String) -> String {
        guard let range = line.range(of: "partial=\"") else { return line }
        let text = line[range.upperBound...].dropLast()
        guard text.count > 40 else { return line }
        return String(line[..<range.upperBound]) + String(text.prefix(40)) + "…\""
    }

    private func logArming(_ change: String, source: String) {
        Trace.line("asr ws bargein \(change) source=\(source) recency=\(voiceRecency)")
    }

    private var loggedMissingProbe = false

    /// Taken and cleared by `handle`.
    private var firedDecision: (decision: BargeInDecision, textAgeMs: Int)?

    private func handle(_ signal: BargeInGate.Signal, text: String?, push: Push) async {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidateText = text
            if firstWordAt == nil { firstWordAt = Date() }
        }

        // `admit(partial:)` returns only `.ignored` or `.bargeIn`.
        guard signal == .bargeIn else { return }

        let firstWord = firstWordAt ?? Date()
        firstWordAt = nil
        onSilence?()
        let traced = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
        if traced, onSilence != nil {
            let milliseconds = Int(Date().timeIntervalSince(firstWord) * 1000)
            FileHandle.standardError.write(Data("[canvas frame] barge-in stop: first word → silence \(milliseconds) ms\n".utf8))
        }

        lastBargeInText = candidateText
        if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" {
            let text = candidateText.replacingOccurrences(of: "\n", with: " ")
            FileHandle.standardError.write(Data("[canvas frame] interruption raised reason=bargeIn partial=\"\(text)\"\n".utf8))
        }
        await push(StartInterruptionFrame(reason: .bargeIn))
        if traced, onSilence == nil {
            // The speaker stopped inside the traversal that just returned.
            let milliseconds = Int(Date().timeIntervalSince(firstWord) * 1000)
            FileHandle.standardError.write(Data("[canvas frame] barge-in stop: first word → silence \(milliseconds) ms (after reset)\n".utf8))
        }
        // After the push: the nodes up to the ASR have reset by then.
        onBargeIn?()
        ProductTurns.noteInterrupted()
        var frustration: [String: ProductEventValue] = ["reason": .string("voice_interrupted_reply")]
        if let trace = TurnTracing.currentTraceId { frustration["trace_id"] = .string(trace) }
        if let fired = firedDecision {
            frustration.merge(fired.decision.productProperties(textAgeMs: fired.textAgeMs)) { current, _ in current }
        }
        firedDecision = nil
        ProductEvents.capture("frustration_signal", frustration)
    }
}

/// Turns whose final the ASR sent; a partial with a sealed id is a late copy, never a barge-in. A
/// lock, not an actor: read on every partial.
enum SealedSpeechTurns {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var sealed: [UUID] = []
    private static let kept = 32

    static func seal(_ operation: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard !sealed.contains(operation) else { return }
        sealed.append(operation)
        if sealed.count > kept { sealed.removeFirst(sealed.count - kept) }
    }

    static func isSealed(_ operation: UUID?) -> Bool {
        guard let operation else { return false }
        lock.lock()
        defer { lock.unlock() }
        return sealed.contains(operation)
    }
}
