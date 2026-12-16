import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Compose
@testable import Stage
@testable import TestSupport

/// Q11 — `TraceProcessor` sits at the tail of the chain: one `TurnTrace` per `UserStoppedSpeakingFrame`,
/// marked from frames that pass it, with `StateFrame`s for the UI.
struct TraceProcessorTests {

    /// Deterministic stand-in for `{ Date.timeIntervalSince1970 }`, the same shape `TurnTraceTests.FakeClock`
    /// uses — genuinely thread-safe because `TurnTrace`'s own clock closure is `@Sendable` and can be invoked
    /// from any isolation domain.
    final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private let times: [TimeInterval]
        private var index = 0
        init(times: [TimeInterval]) { self.times = times }
        func next() -> TimeInterval {
            lock.lock(); defer { lock.unlock() }
            defer { index += 1 }
            precondition(index < times.count, "FakeClock exhausted — test drove more marks than it stamped")
            return times[index]
        }
    }

    /// The production topology, in four nodes:
    static func rig(_ trace: TraceProcessor) async -> ScriptedPipeline {
        await ScriptedPipeline.make(
            [
                PassThroughProcessor(),
                SpeakerSink(queue: SpeechQueue(player: RecordingPlayer()), history: nil),
                trace,
                PassThroughProcessor(),
            ],
            names: ["head", "speaker", "trace", "behindTrace"]
        )
    }

    /// The cause, not the effect: `SpeakerSink` announces `TTSStartedFrame` the first time a chunk reaches it.
    static func startSpeaking(_ sp: ScriptedPipeline, _ text: String = "hello") async {
        await sp.push(TTSTextFrame(chunk: SpeechChunk(text: text, isMidSentence: false)))
    }

    /// The cause, not the effect: `SpeakerSink` announces `TTSStoppedFrame` when the reply's text is done arriving.
    static func stopSpeaking(_ sp: ScriptedPipeline) async {
        await sp.push(LLMResponseEndFrame(stopReason: nil))
    }

    // MARK: - Marks land on the correct turn across an interruption

    @Test("marks land on the correct turn, positively, across a barge-in")
    func marksLandOnCorrectTurnAcrossInterruption() async {
        // Turn 1: 100.0 → 100.9, interrupted at 101.0.
        let clock = FakeClock(times: [
            100.0, 100.2, 100.5, 100.7, 100.9, 101.0,   // turn 1
            200.0, 200.3,                                // turn 2
        ])
        let trace = TraceProcessor(clock: clock.next)
        let sp = await Self.rig(trace)

        // Turn 1.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))       // eou   100.0
        await sp.push(TranscriptionFrame(text: "hello there"))          // asr   100.2 → +200ms
        await sp.push(LLMTextFrame(delta: "Hi"))                        // ttft  100.5 → +500ms
        await Self.startSpeaking(sp)                                     // audio 100.7 → +700ms
        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))  // candidate 100.9
        await sp.pipeline.interrupt(reason: .bargeIn)                   // bargeIn 101.0 → +100ms
        _ = await waitUntil(5) { await trace.lastBargeInDelayMilliseconds != nil }

        let turn1Summary = await trace.currentSummary
        #expect(turn1Summary == "eou→asr 200ms · eou→ttft 500ms · eou→audio 700ms · heard→bargeIn 100ms")

        let delayAfterTurn1 = await trace.lastBargeInDelayMilliseconds
        #expect(delayAfterTurn1 == 100)

        // Turn 2: no interruption, no barge-in candidate, different deltas — proves turn 1's marks did not
        // leak forward into a fresh trace.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))       // eou   200.0
        await sp.push(TranscriptionFrame(text: "second turn"))          // asr   200.3 → +300ms

        let turn2Summary = await trace.currentSummary
        #expect(turn2Summary == "eou→asr 300ms · eou→ttft — · eou→audio —")

        // Positive assertion, not just "turn 2 has no bargeIn mark": the delay from turn 1 is still exactly
        // 100 — the number was neither erased nor overwritten by a turn that was never interrupted.
        let delayAfterTurn2 = await trace.lastBargeInDelayMilliseconds
        #expect(delayAfterTurn2 == 100)
    }


    @Test("the summary string is exactly what TurnTrace.summary produces")
    func summaryMatchesTurnTraceFormat() async {
        let clock = FakeClock(times: [10.0, 10.25, 10.9, 11.05])
        let trace = TraceProcessor(clock: clock.next)
        let sp = await Self.rig(trace)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))   // 10.00
        await sp.push(TranscriptionFrame(text: "hi"))                // 10.25 → +250ms
        await sp.push(LLMTextFrame(delta: "H"))                      // 10.90 → +900ms
        await Self.startSpeaking(sp)                                 // 11.05 → +1050ms

        let summary = await trace.currentSummary
        #expect(summary == "eou→asr 250ms · eou→ttft 900ms · eou→audio 1050ms")
    }

    // MARK: - State sequence for a full turn

    @Test("a full turn's state sequence is exactly listening → thinking → speaking → listening")
    func stateSequenceForFullTurn() async {
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.rig(trace)

        await sp.push(UserStartedSpeakingFrame())
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await Self.startSpeaking(sp)
        await Self.stopSpeaking(sp)

        let collector = StateCollector()
        let collecting = Task {
            for await state in sp.pipeline.states { await collector.append(state) }
        }
        await waitUntil(2) { await collector.states.count >= 5 }
        collecting.cancel()

        // The `.speaking` and the FINAL `.listening` are the two the shipped chain never reached:
        // `InterruptionController` consumed both TTS frames, so the UI stopped at `.thinking` after every
        // successful turn and never came back.
        #expect(await collector.states == [.listening, .thinking, .speaking, .listening])
    }

    // MARK: - Interrupted turn emits OutcomeFrame(.abandoned), and it reaches the tail

    @Test("an interrupted turn emits OutcomeFrame(.abandoned) and it reaches the node behind TraceProcessor")
    func interruptedTurnEmitsAbandonedOutcomeReachingTail() async {
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.rig(trace)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await sp.types(at: 2).contains("UserStoppedSpeakingFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { await sp.types(at: 3).contains("OutcomeFrame") }

        let behindTraceTypes = await sp.types(at: 3)
        #expect(behindTraceTypes.contains("OutcomeFrame"))
    }

    @Test("an interruption with no turn open mints no outcome for a turn that never started")
    func interruptionWithNoOpenTurnEmitsNothing() async {
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.rig(trace)

        // No `UserStoppedSpeakingFrame` — nothing ever opened a turn.
        await sp.pipeline.interrupt(reason: .stopped)
        await sp.settle()
        // A negative assertion cannot be waited on, so it is read after the pipeline has had a full
        // interruption traversal to produce one.
        let behindTraceTypes = await sp.types(at: 3)
        #expect(!behindTraceTypes.contains("OutcomeFrame"),
                "a turn that never started has no outcome to abandon, got \(behindTraceTypes)")

        // And the node is alive, not merely silent: a turn that DOES start and is interrupted still produces
        // exactly one.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await sp.types(at: 2).contains("UserStoppedSpeakingFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { await sp.types(at: 3).contains("OutcomeFrame") }

        let outcomes = await sp.types(at: 3).filter { $0 == "OutcomeFrame" }
        #expect(outcomes.count == 1, "exactly one, for the one turn that started")
    }

    @Test("a turn that already reported an outcome is not abandoned a second time")
    func aTurnWithAnOutcomeIsNotAbandonedAgain() async {
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.rig(trace)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        // The reply completed; `AssistantContextAggregator` reported it.
        await sp.push(OutcomeFrame(outcome: .answered(
            VoiceReply(text: "done", dispatch: nil, refusalReason: nil)
        )))
        _ = await waitUntil(5) { await sp.types(at: 3).contains("OutcomeFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        await sp.settle()

        let outcomes = await sp.types(at: 3).filter { $0 == "OutcomeFrame" }
        #expect(outcomes.count == 1, "one turn, one outcome (I3), got \(outcomes.count)")

        // The positive control.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        _ = await waitUntil(5) { await sp.types(at: 2).contains("UserStoppedSpeakingFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { await sp.types(at: 3).filter { $0 == "OutcomeFrame" }.count == 2 }

        let afterSecondTurn = await sp.frames(at: 3).compactMap { ($0 as? OutcomeFrame)?.outcome }
        #expect(afterSecondTurn.count == 2, "got \(afterSecondTurn)")
        #expect(afterSecondTurn.last?.isAbandoned == true)
    }

    // MARK: - LastBargeInDelayMilliseconds, from the first candidate chunk

    @Test("lastBargeInDelayMilliseconds is the delta from the first candidate chunk to the barge-in, with an injected clock")
    func bargeInDelayFromFirstCandidateChunk() async {
        let clock = FakeClock(times: [50.0, 50.4, 50.9, 51.0])
        let trace = TraceProcessor(clock: clock.next)
        let sp = await Self.rig(trace)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))                         // eou 50.0
        await Self.startSpeaking(sp)                                                      // firstAudio 50.4, now speaking
        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))       // candidate 50.9
        await sp.pipeline.interrupt(reason: .bargeIn)                                     // bargeIn 51.0 → +100ms from the candidate
        _ = await waitUntil(5) { await trace.lastBargeInDelayMilliseconds != nil }

        let delay = await trace.lastBargeInDelayMilliseconds
        #expect(delay == 100)
    }

    /// Mutation note.
    @Test("a barge-in with no candidate chunk (never spoke, or interrupted while thinking) reports no delay")
    func bargeInWithNoCandidateReportsNoDelay() async {
        let clock = FakeClock(times: [60.0, 60.5, 61.0, 61.4, 61.9, 62.0])
        let trace = TraceProcessor(clock: clock.next)
        let sp = await Self.rig(trace)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))   // eou 60.0 — never reaches TTSStartedFrame
        _ = await waitUntil(5) { await trace.currentSummary != nil }
        // Positive: the turn really opened, so the `nil` below is this processor's answer rather than the
        // absence of one.
        #expect(await trace.currentSummary == "eou→asr — · eou→ttft — · eou→audio —")

        await sp.pipeline.interrupt(reason: .bargeIn)               // bargeIn 60.5, but no candidate was ever seen
        await sp.settle()

        let delay = await trace.lastBargeInDelayMilliseconds
        #expect(delay == nil)

        // Positive: the very same processor, given a candidate, produces a real number.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))                    // eou 61.0
        await Self.startSpeaking(sp)                                                 // firstAudio 61.4
        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))  // candidate 61.9
        await sp.pipeline.interrupt(reason: .bargeIn)                                // bargeIn 62.0
        _ = await waitUntil(5) { await trace.lastBargeInDelayMilliseconds != nil }

        #expect(await trace.lastBargeInDelayMilliseconds == 100)
    }

    // MARK: - Everything is forwarded

    /// Mutation note.
    @Test("TraceProcessor is a tail observer, not a filter — everything is forwarded, unchanged, in order")
    func forwardsEverythingItDoesNotConsume() async {
        let trace = TraceProcessor(clock: { 0 })
        let sp = await Self.rig(trace)

        await sp.push(ProbeFrame(1))
        await sp.push(UserStartedSpeakingFrame())
        await sp.push(ProbeFrame(2))
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(TranscriptionFrame(text: "hello"))
        await sp.push(LLMTextFrame(delta: "Hi"))
        await Self.startSpeaking(sp)
        await sp.push(ProbeFrame(3))
        await Self.stopSpeaking(sp)

        let probeIDs = await sp.probeIDs(at: 3)
        #expect(probeIDs == [1, 2, 3])

        // Every consumed frame still crosses, because `process` always returns `.pass` — TraceProcessor never
        // takes ownership.
        let forwardedTypes = await sp.types(at: 3)
        #expect(forwardedTypes.contains("TranscriptionFrame"))
        #expect(forwardedTypes.contains("LLMTextFrame"))
        #expect(forwardedTypes.contains("TTSStartedFrame"))
        #expect(forwardedTypes.contains("TTSStoppedFrame"))

        // The positive half.
        let states = await sp.frames(at: 3).compactMap { ($0 as? StateFrame)?.state }
        #expect(states == [.listening, .thinking, .speaking, .listening],
                "a tail OBSERVER still emits; forwarding alone is what an empty body does, got \(states)")
    }

    // MARK: - Turn timing line, through the real tail

    /// Stands in for `LLMProcessor`: it answers an `LLMRequestFrame` inline, holding its node while the reply
    /// streams, so the `TranscriptionFrame` `UserContextAggregator` forwards behind the request reaches the
    /// tail after the reply, as in production.
    actor FakeVoiceModel: FrameProcessor {
        let endsReply: Bool
        init(endsReply: Bool) { self.endsReply = endsReply }
        func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
            guard let request = frame as? LLMRequestFrame else { return .pass }
            await push(LLMResponseStartFrame(turnID: request.operationID))
            await push(ReplyFirstTokenFrame(turnID: request.operationID))
            await push(LLMTextFrame(delta: "Hello there."))
            await push(LLMTextBlockEndFrame())
            if endsReply { await push(LLMResponseEndFrame(stopReason: nil)) }
            return .consumed
        }
    }

    /// The production order from the ASR to `trace` (`VoicePipelineFactory`), with the nodes that do not
    /// touch these frames left out: the head stands in for the ASR.
    static func timingRig(
        _ trace: TraceProcessor, endsReply: Bool,
        confirmationPending: (@Sendable () async -> Bool)? = nil,
        anchor: AnchoredTurnProcessor.Selection? = nil,
        player: any UtterancePlaying = StreamingRecordingPlayer()
    ) async -> ScriptedPipeline {
        var nodes: [any FrameProcessor] = [PassThroughProcessor()]
        if let anchor { nodes.append(AnchoredTurnProcessor(selection: { anchor })) }
        nodes += [
            UserContextAggregator(store: ConversationHistoryStore(),
                                  confirmationPending: confirmationPending, trace: { _ in }),
            FakeVoiceModel(endsReply: endsReply),
            CueProcessor(resetCues: { _ in }),
            SpeechChunkerProcessor(),
            SpeakerSink(queue: SpeechQueue(player: player), history: nil),
            trace,
            PassThroughProcessor(),
        ]
        return await ScriptedPipeline.make(nodes)
    }

    /// A player whose audio never starts: each utterance waits until it is cancelled, and its start is never
    /// reported.
    actor NoAudioPlayer: UtterancePlaying {
        private var waiters: [CheckedContinuation<Void, Never>] = []
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            await withCheckedContinuation { waiters.append($0) }
        }
        func cancelCurrent() async {
            let all = waiters
            waiters = []
            for waiter in all { waiter.resume() }
        }
    }

    /// What the trace node saw, by type name: the rig's second-to-last node.
    static func traceTypes(_ sp: ScriptedPipeline) async -> [String] {
        let count = await sp.taps.count
        return await sp.types(at: count - 2)
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored = false
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    /// The timing clock, read once per timed frame in arrival order.
    final class TimingClock: @unchecked Sendable {
        private let lock = NSLock()
        private let times: [TimeInterval]
        private var index = 0
        init(times: [TimeInterval]) { self.times = times }
        func next() -> TimeInterval {
            lock.lock(); defer { lock.unlock() }
            defer { index += 1 }
            return times[min(index, times.count - 1)]
        }
    }

    final class LineSink: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    @Test("the timing line is filled in pipeline order, with the transcript arriving after the reply")
    func timingLineInPipelineOrder() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000AA")!
        // stop, reply start, first token, reply opened on the speaker, first audio.
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.5])
        let sink = LineSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        let sp = await Self.timingRig(trace, endsReply: true)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        // What the ASR pushes at its final transcript: the stamp, then the text.
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "what is on the board", operationID: op))
        _ = await waitUntil(5) { !sink.lines.isEmpty }

        // The order this test exists for: the reply reached the tail before the transcript that caused it.
        let order = await Self.traceTypes(sp).filter {
            ["TTSStartedFrame", "TranscriptionFrame"].contains($0)
        }
        #expect(order.first == "TTSStartedFrame")
        #expect(sink.lines == ["turn timing op=\(op.uuidString) silence=600 stop_to_final=200"
            + " final_to_token=300 token_to_audio=1000 stop_to_audio=1500 stop_to_tts=700"
            + " plan=unknown end=audio"])
    }

    @Test("with the device's speech start behind the speaker, the line is written at first audio")
    func timingLineAtFirstAudio() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000BB")!
        // stop, plan, reply start, first token, reply opened on the speaker, first audio.
        let clock = TimingClock(times: [10.0, 10.1, 10.25, 10.5, 10.7, 10.9])
        let sink = LineSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        let sp = await Self.timingRig(trace, endsReply: false)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        await trace.recordPlan(.speculative, operationID: op)
        await sp.push(TranscriptionFrame(text: "what is on the board", operationID: op))
        // `SpeakerSink` sends `SpeechStartedFrame` downstream once the player reports the first sample; the
        // line is written there.
        _ = await waitUntil(5) { !sink.lines.isEmpty }
        #expect(await Self.traceTypes(sp).contains("SpeechStartedFrame"))

        #expect(sink.lines == ["turn timing op=\(op.uuidString) silence=600 stop_to_final=200"
            + " final_to_token=300 token_to_audio=400 stop_to_audio=900 stop_to_tts=700"
            + " plan=speculative end=audio"])
    }

    static func line(_ op: UUID, _ rest: String) -> String { "turn timing op=\(op.uuidString) \(rest)" }

    @Test("a confirmation question, then its spoken answer with no request: each turn is written once")
    func timingAcrossConfirmationAnswer() async {
        let a = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000A1")!
        let b = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000B1")!
        let c = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000C1")!
        // A: stop, reply start, token, tts, first audio, reply end.
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.0, 11.5, 20.0, 20.5, 20.6, 20.8,
                                        30.0, 30.2, 30.4, 30.6, 30.7, 31.0])
        let sink = LineSink()
        let pending = Flag()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        let sp = await Self.timingRig(trace, endsReply: true, confirmationPending: { pending.value })

        // Turn A: the reply asks the question.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: a, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "send this to the agent", operationID: a))
        _ = await waitUntil(5) { sink.lines.count == 1 }

        // Turn B: "yes".
        pending.value = true
        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.5))
        await sp.push(FinalTranscriptTimeFrame(operationID: b, stoppedAt: 20.0, at: 20.2))
        await sp.push(TranscriptionFrame(text: "yes", operationID: b))
        await sp.push(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "s", announces: .append)))
        _ = await waitUntil(5) { await Self.traceTypes(sp).filter { $0 == "TTSStoppedFrame" }.count == 2 }
        pending.value = false

        // Turn C: an ordinary turn, unaffected.
        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.4))
        await sp.push(FinalTranscriptTimeFrame(operationID: c, stoppedAt: 30.0, at: 30.1))
        await sp.push(TranscriptionFrame(text: "what is next", operationID: c))
        _ = await waitUntil(5) { sink.lines.count == 3 }

        #expect(sink.lines == [
            Self.line(a, "silence=600 stop_to_final=200 final_to_token=300 token_to_audio=500"
                + " stop_to_audio=1000 stop_to_tts=700 plan=unknown end=audio"),
            Self.line(b, "silence=500 stop_to_final=200 final_to_token=unknown token_to_audio=unknown"
                + " stop_to_audio=unknown stop_to_tts=unknown plan=unknown end=superseded"),
            Self.line(c, "silence=400 stop_to_final=100 final_to_token=300 token_to_audio=300"
                + " stop_to_audio=700 stop_to_tts=600 plan=unknown end=audio"),
        ])
    }

    @Test("a highlight-and-ask turn keeps the ASR's operation id, so its reply is measured")
    func timingForAnchoredTurn() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000D1")!
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.5])
        let sink = LineSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        let sp = await Self.timingRig(trace, endsReply: true, anchor: .init(
            islandID: "island-main", blockID: "b1", text: "the highlighted paragraph"))

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "why is this here", operationID: op))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("TTSStoppedFrame") }

        // Stop, reply start, token, tts, first audio.
        #expect(sink.lines == [Self.line(op, "silence=600 stop_to_final=200 final_to_token=300"
            + " token_to_audio=1000 stop_to_audio=1500 stop_to_tts=700 plan=unknown end=audio")])
    }

    @Test("a barge-in mid-reply writes the turn as interrupted with what it measured")
    func timingAcrossBargeIn() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000E1")!
        // stop, reply start, token, tts, interruption.
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.0])
        let sink = LineSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        // Its audio never starts, so the interruption is what writes the line.
        let sp = await Self.timingRig(trace, endsReply: false, player: NoAudioPlayer())

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "tell me everything", operationID: op))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("TTSStartedFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { !sink.lines.isEmpty }

        #expect(sink.lines == [Self.line(op, "silence=600 stop_to_final=200 final_to_token=300"
            + " token_to_audio=unknown stop_to_audio=unknown stop_to_tts=700 plan=unknown end=interrupted")])
    }

    @Test("an outcome that is not this turn's does not close a spoken turn")
    func strayOutcomeDoesNotCloseTurn() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000000F1")!
        // stop, reply start, token, tts, first audio.
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 10.9])
        let sink = LineSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append)
        let sp = await Self.timingRig(trace, endsReply: false)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        // A typed turn's outcome, and a duplicate of it, before this turn's reply.
        let typed = VoiceReply(text: "typed answer", dispatch: nil, refusalReason: nil)
        await sp.push(OutcomeFrame(outcome: .answered(typed)))
        await sp.push(OutcomeFrame(outcome: .answered(typed)))
        #expect(sink.lines.isEmpty)
        await sp.push(TranscriptionFrame(text: "and the spoken one", operationID: op))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("TTSStartedFrame") }
        await sp.push(SpeechStartedFrame(text: "Hello there."))
        _ = await waitUntil(5) { !sink.lines.isEmpty }

        #expect(sink.lines == [Self.line(op, "silence=600 stop_to_final=200 final_to_token=300"
            + " token_to_audio=400 stop_to_audio=900 stop_to_tts=700 plan=unknown end=audio")])
    }

    // MARK: - OnTurn, the structured record for telemetry

    final class TurnSink: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [(TurnTiming.Record, Int?)] = []
        func append(_ record: TurnTiming.Record, _ delay: Int?) { lock.lock(); stored.append((record, delay)); lock.unlock() }
        var records: [TurnTiming.Record] { lock.lock(); defer { lock.unlock() }; return stored.map(\.0) }
        var delays: [Int?] { lock.lock(); defer { lock.unlock() }; return stored.map(\.1) }
    }

    @Test("onTurn receives each completed turn once, the same turn the line was written for")
    func onTurnOncePerTurn() async {
        let a = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000001A1")!
        let b = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000001B1")!
        let clock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.0, 11.5, 20.0, 20.2, 20.4, 20.6, 20.7, 21.0])
        let sink = LineSink()
        let turns = TurnSink()
        let trace = TraceProcessor(clock: { 0 }, timingClock: clock.next, log: sink.append,
                                   onTurn: { turns.append($0, $1) })
        let sp = await Self.timingRig(trace, endsReply: true)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: a, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "first question", operationID: a))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("TTSStoppedFrame") }
        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.4))
        await sp.push(FinalTranscriptTimeFrame(operationID: b, stoppedAt: 20.0, at: 20.1))
        await sp.push(TranscriptionFrame(text: "second question", operationID: b))
        _ = await waitUntil(5) { sink.lines.count == 2 }
        await sp.settle()

        #expect(turns.records.map(\.operationID) == [a, b])
        #expect(turns.records.map(\.end) == [.audio, .audio])
        #expect(turns.records.map(\.line) == sink.lines)
        #expect(turns.delays == [nil, nil])
    }

    @Test("an interrupted turn reaches onTurn with the barge-in delay this node measured")
    func onTurnCarriesBargeInDelay() async {
        let op = UUID(uuidString: "6F9A2C1E-0000-4000-8000-0000000001E1")!
        let timingClock = TimingClock(times: [10.0, 10.25, 10.5, 10.7, 11.0])
        // `TurnTrace`'s clock: every read is 100 ms after the one before.
        let ticks = TimingClock(times: (0..<200).map { 50.0 + Double($0) * 0.1 })
        let sink = LineSink()
        let turns = TurnSink()
        let trace = TraceProcessor(clock: ticks.next, timingClock: timingClock.next, log: sink.append,
                                   onTurn: { turns.append($0, $1) })
        let sp = await Self.timingRig(trace, endsReply: false, player: NoAudioPlayer())

        await sp.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.6))
        await sp.push(FinalTranscriptTimeFrame(operationID: op, stoppedAt: 10.0, at: 10.2))
        await sp.push(TranscriptionFrame(text: "tell me everything", operationID: op))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("TTSStartedFrame") }
        await sp.push(VoiceActivityFrame(probability: 0.9, isAboveThreshold: true))
        _ = await waitUntil(5) { await Self.traceTypes(sp).contains("VoiceActivityFrame") }
        await sp.pipeline.interrupt(reason: .bargeIn)
        _ = await waitUntil(5) { !turns.records.isEmpty }
        await sp.settle()

        let measured = await trace.lastBargeInDelayMilliseconds
        #expect(measured != nil)
        #expect(turns.records.map(\.end) == [.interrupted])
        #expect(turns.delays == [measured])
        #expect(turns.records.map(\.line) == sink.lines)
    }
}

/// Collects `Pipeline.states` off-actor, so a test can bound its wait with `waitUntil` instead of parking on
/// `AsyncIterator.next` with nothing to time it out.
private actor StateCollector {
    private(set) var states: [ConversationState] = []
    func append(_ state: ConversationState) { states.append(state) }
}
