import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage
@testable import Work
@testable import TestSupport

struct SpeechProcessorsTests {

    // MARK: - Doubles

    actor PushRecorder {
        private(set) var pushed: [(String, Direction)] = []
        private(set) var recorded: [any Frame] = []
        func record(_ frame: any Frame, _ direction: Direction) {
            pushed.append((String(describing: type(of: frame)), direction))
            recorded.append(frame)
        }
        var types: [String] { pushed.map(\.0) }
        var frames: [(String, Direction)] { pushed }
        /// The spoken text of every `TTSTextFrame` pushed, in order — what a flush assertion needs in order
        /// to be positive rather than merely an absence.
        var texts: [String] { recorded.compactMap { ($0 as? TTSTextFrame)?.chunk.text } }
    }

    func recordingPush(_ recorder: PushRecorder) -> Push {
        Push { frame, direction in await recorder.record(frame, direction) }
    }

    /// A gate a manual `Push` can suspend on, and a test can release — the unit-test-level equivalent of
    /// `ScriptedPipeline`'s `ParkingProcessor`, used here because the resume race under test
    /// (`interrupted(push:)` interleaving with an in-flight `process`) happens on `SpeakerSink` itself, one
    /// level below anything `ProcessorNode` wraps.
    actor Gate {
        private var continuation: CheckedContinuation<Void, Never>?
        func wait() async {
            await withCheckedContinuation { continuation = $0 }
        }
        func release() {
            continuation?.resume()
            continuation = nil
        }
    }

    // MARK: - SpeechChunkerProcessor: flush

    @Test("the chunker flushes its pending tail on LLMResponseEndFrame")
    func flushesOnResponseEnd() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        let disposition1 = await processor.process(
            LLMTextFrame(delta: "It took 3."), push: recordingPush(recorder)
        )
        #expect(disposition1 == .consumed)
        #expect(await recorder.types.isEmpty)

        let disposition2 = await processor.process(
            LLMResponseEndFrame(stopReason: nil), push: recordingPush(recorder)
        )
        #expect(disposition2 == .pass)
        let pushed = await recorder.frames
        #expect(pushed.map(\.0) == ["TTSTextFrame"])
    }

    @Test("the chunker flushes its pending tail even when the stream ends in error")
    func flushesOnErrorStopReason() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        _ = await processor.process(
            LLMTextFrame(delta: "The build failed at step 3."), push: recordingPush(recorder)
        )
        #expect(await recorder.types.isEmpty)

        let disposition = await processor.process(
            LLMResponseEndFrame(stopReason: "error"), push: recordingPush(recorder)
        )
        #expect(disposition == .pass)
        #expect(await recorder.types == ["TTSTextFrame"])
    }

    /// The model's opening sentence ended in a bare period, with the tool call's JSON arriving next — ~6s later.
    @Test("the chunker flushes its pending tail on LLMTextBlockEndFrame, not only LLMResponseEndFrame")
    func flushesOnTextBlockEnd() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        // Short enough (< the default 40-character first-chunk cut) that this is testing the flush signal,
        // not the chunker's unrelated early-cut-for-latency regime.
        let disposition1 = await processor.process(
            LLMTextFrame(delta: "Let me draw that for you."), push: recordingPush(recorder)
        )
        #expect(disposition1 == .consumed)
        #expect(await recorder.types.isEmpty)

        let disposition2 = await processor.process(
            LLMTextBlockEndFrame(), push: recordingPush(recorder)
        )
        #expect(disposition2 == .consumed, "nothing downstream needs a mid-turn text-block boundary")
        let texts = await recorder.texts
        #expect(texts == ["Let me draw that for you."])
    }

    /// The existing "3.8 is not a sentence end" rule (`SpeechChunker`, untouched by this fix) must keep
    /// holding across ordinary deltas — `LLMTextBlockEndFrame` only flushes when it actually arrives, not on
    /// every trailing period.
    @Test("a decimal split across deltas inside one block still joins, unflushed until the block actually ends")
    func decimalStillJoinsWithinOneBlock() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        _ = await processor.process(LLMTextFrame(delta: "The value is 3."), push: recordingPush(recorder))
        #expect(await recorder.types.isEmpty)
        _ = await processor.process(LLMTextFrame(delta: "8 seconds."), push: recordingPush(recorder))
        #expect(await recorder.types.isEmpty, "a pending decimal must not flush early just because a delta arrived")

        _ = await processor.process(LLMTextBlockEndFrame(), push: recordingPush(recorder))
        let texts = await recorder.texts
        #expect(texts == ["The value is 3.8 seconds."])
    }

    @Test("the chunker also flushes on a confirmation request")
    func flushesOnConfirmationRequest() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        _ = await processor.process(
            LLMTextFrame(delta: "Should I dispatch this"), push: recordingPush(recorder)
        )
        #expect(await recorder.types.isEmpty)

        let disposition = await processor.process(
            ConfirmationRequestFrame(brief: "dispatch the fix"), push: recordingPush(recorder)
        )
        #expect(disposition == .pass)
        #expect(await recorder.types == ["TTSTextFrame"])
    }

    /// Mutation note.
    @Test("interruption destroys the chunker's buffer instead of flushing it")
    func interruptionClearsBuffer() async throws {
        let processor = SpeechChunkerProcessor()
        let recorder = PushRecorder()

        _ = await processor.process(
            LLMTextFrame(delta: "This will never be spoken."), push: recordingPush(recorder)
        )
        await processor.interrupted(push: recordingPush(recorder))

        // Nothing was pushed by the interruption itself...
        #expect(await recorder.types.isEmpty)

        // ...and a subsequent flush proves the buffer is really gone, not merely un-flushed.
        let disposition = await processor.process(
            LLMResponseEndFrame(stopReason: nil), push: recordingPush(recorder)
        )
        #expect(disposition == .pass)
        #expect(await recorder.types.isEmpty)

        // The positive control.
        _ = await processor.process(
            LLMTextFrame(delta: "This one is spoken."), push: recordingPush(recorder)
        )
        _ = await processor.process(
            LLMResponseEndFrame(stopReason: nil), push: recordingPush(recorder)
        )
        let spoken = await recorder.texts
        #expect(spoken == ["This one is spoken."],
                "the buffer was cleared, not the chunker — and the destroyed turn's words are not in it, got \(spoken)")
    }

    // MARK: - Full-chain behaviour (order, streaming, TTSStopped)

    @Test("TTSTextFrames are emitted before LLMResponseEndFrame arrives, and SpokenTextFrames arrive in order")
    func streamingOrderAndSpokenTextFrames() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let sp = await ScriptedPipeline.make(
            [SpeechChunkerProcessor(), SpeakerSink(queue: queue, history: nil)],
            names: ["Chunker", "Speaker"]
        )

        // Three complete sentences in one delta: the chunker emits all three TTSTextFrames from a single
        // `process` call, and the speaker's node dequeues and fully processes each — pushing its upstream
        // frames — one at a time, in order, before the next is dequeued.
        await sp.pipeline.push(LLMTextFrame(delta: "One. Two. Three. "))
        // The condition, not quiescence: three chunks have to be cut, spoken and reported back upstream, and
        // this is one of the suites the wave-1 review caught going red under load having seen only the first
        // two (I7).
        for expected in 1...3 {
            _ = await waitUntil(5) {
                await sp.frames(at: 0).compactMap { ($0 as? SpokenTextFrame)?.text }.count >= expected
            }
            await player.release()
        }
        _ = await waitUntil(5) {
            await sp.frames(at: 0).compactMap { ($0 as? SpokenTextFrame)?.text }.count >= 3
        }

        // `ScriptedPipeline.make` already ran `Pipeline.start`, which sends a `StartFrame` through the head
        // first — correctly forwarded by this processor's pass-through default, so it is the head tap's first
        // frame.
        let chunkerFrames = await sp.frames(at: 0)
        let queueAdmissionTypes = await sp.types(at: 0)
            .filter { $0 != "SpeechStartedFrame" && $0 != "UtterancePlayedFrame" }
        #expect(queueAdmissionTypes == [
            "StartFrame", "LLMTextFrame", "TTSStartedFrame", "SpokenTextFrame", "SpokenTextFrame", "SpokenTextFrame",
        ])
        #expect(chunkerFrames.contains { ($0 as? SpeechStartedFrame)?.text == "One." },
                "the device-start callback must be observable separately from queue admission")

        let spokenTexts = chunkerFrames.compactMap { ($0 as? SpokenTextFrame)?.text }
        #expect(spokenTexts == ["One.", "Two.", "Three."])

        // Proof the reply is spoken while still being written: the tap right before the speaker already has a
        // TTSTextFrame from the first push, before LLMResponseEndFrame has been sent at all.
        let speakerTypesBeforeEnd = await sp.types(at: 1)
        #expect(speakerTypesBeforeEnd.contains("TTSTextFrame"))
        #expect(!speakerTypesBeforeEnd.contains("LLMResponseEndFrame"))

        await sp.pipeline.push(LLMResponseEndFrame(stopReason: nil))
        _ = await waitUntil(5) { await sp.types(at: 1).contains("LLMResponseEndFrame") }

        // `#require`, not `!`.
        let speakerTypesAfterEnd = await sp.types(at: 1)
        let ttsTextIndex = try #require(
            speakerTypesAfterEnd.firstIndex(of: "TTSTextFrame"),
            "no TTSTextFrame reached the speaker at all, got \(speakerTypesAfterEnd)")
        let responseEndIndex = try #require(
            speakerTypesAfterEnd.firstIndex(of: "LLMResponseEndFrame"),
            "no LLMResponseEndFrame reached the speaker at all, got \(speakerTypesAfterEnd)")
        #expect(ttsTextIndex < responseEndIndex)
    }

    @Test("TTSStoppedFrame lands exactly once, after the last SpokenTextFrame")
    func ttsStoppedLandsOnceAfterLastChunk() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let sp = await ScriptedPipeline.make(
            [SpeechChunkerProcessor(), SpeakerSink(queue: queue, history: nil)],
            names: ["Chunker", "Speaker"]
        )

        await sp.pipeline.push(LLMTextFrame(delta: "One. Two. "))
        _ = await waitUntil(5) {
            await sp.frames(at: 0).compactMap { ($0 as? SpokenTextFrame)?.text }.count >= 2
        }
        await sp.pipeline.push(LLMResponseEndFrame(stopReason: nil))
        _ = await waitUntil(5) { await sp.types(at: 0).contains("TTSStoppedFrame") }

        let chunkerTypes = await sp.types(at: 0)
        let stoppedCount = chunkerTypes.filter { $0 == "TTSStoppedFrame" }.count
        #expect(stoppedCount == 1)

        // `#require` rather than `!`, for the same reason as above: a missing frame must read as a diagnosis,
        // not as a signal 5 that aborts every remaining test in the file.
        let lastSpokenIndex = try #require(
            chunkerTypes.lastIndex(of: "SpokenTextFrame"),
            "no SpokenTextFrame reached the chunker upstream, got \(chunkerTypes)")
        let stoppedIndex = try #require(
            chunkerTypes.firstIndex(of: "TTSStoppedFrame"),
            "no TTSStoppedFrame reached the chunker upstream, got \(chunkerTypes)")
        #expect(lastSpokenIndex < stoppedIndex)
    }

    @Test("the response end closes a reply-streaming TTS session without waiting for playback")
    func responseEndClosesStreamingTtsSession() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "The response begins", isMidSentence: true)),
            push: push
        )
        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "and ends here.", isMidSentence: false)),
            push: push
        )

        // The close happens on LLMResponseEndFrame — not after a player finishes audibly — so the mic and
        // barge-in remain responsive while already-scheduled session frames drain.
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)

        #expect(await player.enqueued == [
            SpeechChunk(text: "The response begins", isMidSentence: true),
            SpeechChunk(text: "and ends here.", isMidSentence: false),
        ])
        #expect(await player.finished == 1)
    }

    @Test("a confirmed dispatch replaces the permission prompt with a spoken acknowledgement")
    func confirmedDispatchSpeaksAcknowledgement() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }
        let acknowledgement = "Okay, I've sent that to the session."

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Should I send that?", isMidSentence: false)),
            push: push
        )
        _ = await sink.process(
            OutcomeFrame(outcome: .dispatched(
                brief: "create usermd.md", spoken: acknowledgement, announces: .replace
            )),
            push: push
        )

        #expect(await player.cancelled == 1,
                "the stale permission prompt must not keep speaking after confirmation")
        #expect(await player.enqueued == [
            SpeechChunk(text: "Should I send that?", isMidSentence: false),
            SpeechChunk(text: acknowledgement, isMidSentence: false),
        ])
        #expect(await player.finished == 1)
        // The acknowledgement counts as spoken when the player starts it, which arrives on a hop off this
        // actor rather than inside `process`.
        _ = await waitUntil(2) {
            await recorder.recorded.contains { ($0 as? SpokenTextFrame)?.text == acknowledgement }
        }
        let recorded = await recorder.recorded
        let spokenTexts = recorded.compactMap { ($0 as? SpokenTextFrame)?.text }
        #expect(spokenTexts.contains(acknowledgement))
    }

    // MARK: - An unasked dispatch stays conversationally quiet

    @Test("an unasked dispatch adds no stock hand-off sentence")
    func unaskedDispatchAppendsAfterTheReply() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(
                text: "You're right, I do have context about the islands architecture.",
                isMidSentence: false)),
            push: push
        )
        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(
                text: "But for specific copy-paste behaviour I'd need to check.",
                isMidSentence: false)),
            push: push
        )
        _ = await sink.process(
            OutcomeFrame(outcome: .dispatched(
                brief: "how copy-paste works", spoken: "", announces: .append
            )),
            push: push
        )

        // A quiet dispatch adds no audio and cannot close the model reply.
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        #expect(await waitUntil(2) { await recorder.recorded.compactMap { ($0 as? SpokenTextFrame)?.text }.count == 2 })

        #expect(await player.cancelled == 0,
                "nobody was asked, so nothing already queued is stale")
        #expect(await player.enqueued == [
            SpeechChunk(text: "You're right, I do have context about the islands architecture.",
                        isMidSentence: false),
            SpeechChunk(text: "But for specific copy-paste behaviour I'd need to check.",
                        isMidSentence: false),
        ])
        // One session, closed once, after the last chunk.
        #expect(await player.began == 1)
        #expect(await player.finished == 1)

        let types = await recorder.types
        #expect(types.filter { $0 == "TTSStartedFrame" }.count == 2,
                "the reply already started; appending must not start a second one")

        let recorded = await recorder.recorded
        #expect(recorded.compactMap { ($0 as? SpokenTextFrame)?.text } == [
            "You're right, I do have context about the islands architecture.",
            "But for specific copy-paste behaviour I'd need to check.",
        ], "the tool call must not manufacture a spoken hand-off")
    }

    @Test("an unasked dispatch after the reply has ended remains quiet")
    func unaskedDispatchAfterReplyEndedOpensItsOwnReply() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Here is the answer.", isMidSentence: false)),
            push: push
        )
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        // `StreamingRecordingPlayer` reports the tail played immediately, so the reply is over by the time
        // this returns.
        _ = await waitUntil(2) {
            await recorder.types.contains("TTSStoppedFrame")
        }

        _ = await sink.process(
            OutcomeFrame(outcome: .dispatched(
                brief: "how copy-paste works", spoken: "", announces: .append
            )),
            push: push
        )

        #expect(await player.enqueued == [
            SpeechChunk(text: "Here is the answer.", isMidSentence: false),
        ])
        let types = await recorder.types
        #expect(types.filter { $0 == "TTSStartedFrame" }.count == 2,
                "the silent outcome opens no second reply")
    }

    @Test("a silent dispatch outcome adds nothing for a barge-in to discard")
    func silentDispatchAddsNoSpeechTail() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Here is the answer.", isMidSentence: false)),
            push: push
        )
        _ = await sink.process(
            OutcomeFrame(outcome: .dispatched(
                brief: "how copy-paste works", spoken: "", announces: .append
            )),
            push: push
        )

        #expect(await player.enqueued == [
            SpeechChunk(text: "Here is the answer.", isMidSentence: false),
        ])
        #expect(await player.cancelled == 0)
    }

    @Test("a lookup outcome itself stays quiet — dispatch uses a spoken outcome instead")
    func lookingUpSpeaksNothing() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }

        _ = await sink.process(OutcomeFrame(outcome: .lookingUp(brief: "callers of X")), push: push)

        #expect(await player.enqueued.isEmpty)
        #expect(await player.cancelled == 0, "nothing in flight is interrupted for a lookup")
        let recorded = await recorder.recorded
        #expect(!recorded.contains { $0 is SpokenTextFrame })
    }

    @Test("a barge-in mid-stream leaves no further SpokenTextFrame reaching the head")
    func noFurtherSpokenTextFrameAfterBargeIn() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let parker = ParkingProcessor(parkOn: { $0 is TTSTextFrame })
        let sp = await ScriptedPipeline.make(
            [parker, SpeakerSink(queue: queue, history: nil)],
            names: ["Parker", "Speaker"]
        )

        // Push two chunks.
        await sp.pipeline.push(TTSTextFrame(chunk: SpeechChunk(text: "first", isMidSentence: false)))
        await sp.pipeline.push(TTSTextFrame(chunk: SpeechChunk(text: "second", isMidSentence: false)))

        _ = await waitUntil(2) { await parker.isParked }

        await sp.pipeline.interrupt(reason: .bargeIn)
        // Give the interruption time to fully traverse and flush every node — including `Parker`'s — before
        // the parked delivery is released.
        try await Task.sleep(for: .milliseconds(50))

        await parker.release()
        await sp.settle()

        // The first chunk's stale-epoch delivery is refused at the door of `SpeakerSink`'s node; the second
        // was dropped before ever leaving `Parker`'s node.
        let speakerTypes = await sp.types(at: 1)
        #expect(!speakerTypes.contains("TTSTextFrame"))
        #expect(await player.played.isEmpty)
    }

    // MARK: - SpeakerSink: side effects do not survive a resume after interruption

    @Test("a SpeakerSink delivery already in flight when interrupted does not enqueue into the live queue on resume")
    func resumedDeliveryDoesNotEnqueueAfterInterruption() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let sink = SpeakerSink(queue: queue, history: nil)
        let recorder = PushRecorder()
        let gate = Gate()
        let hasParked = ParkedFlag()

        // A `Push` whose first call (the `TTSStartedFrame`) suspends until released — holding `process` open
        // on its `await push(...)` line, exactly the interleaving `FrameProcessor.interrupted(push:)`
        // documents: `interrupted` runs on the SAME actor while this delivery is parked mid-`await`, because
        // a suspended `process` releases the actor.
        let parkingPush = Push { frame, direction in
            if frame is TTSStartedFrame, await !hasParked.value {
                await hasParked.set(true)
                await gate.wait()
            }
            await recorder.record(frame, direction)
        }

        let delivery = Task {
            await sink.process(
                TTSTextFrame(chunk: SpeechChunk(text: "hello", isMidSentence: false)),
                push: parkingPush
            )
        }

        _ = await waitUntil(2) { await hasParked.value }

        // The interruption lands while `process` above is still suspended.
        await sink.interrupted(push: Push { _, _ in })

        await gate.release()
        _ = await delivery.value

        // The pushes this delivery made are the frame graph's problem, not this test's — an epoch would
        // refuse them downstream. What this test pins is the side effect nothing else protects: the resumed
        // delivery must not have handed stale audio to the live queue.
        #expect(await player.played.isEmpty)
    }

    // MARK: - A question that has been answered stops speaking

    /// `SpeakerSink` is the only node that touches the speech queue, so it is also the only node that can cut
    /// one utterance out of it.
    @Test("a SpeechCancelFrame silences the speech its owner put in the queue")
    func speechCancelFrameCutsTheOwnersSpeech() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let push = Push { _, _ in }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Shall I go ahead? Say yes go ahead, or no stop.",
                                            isMidSentence: false),
                         owner: "gate-1"),
            push: push
        )
        _ = await sink.process(SpeechCancelFrame(owner: "gate-1"), push: push)

        #expect(await player.cancelled == 1,
                "the prompt kept asking a question that had already been answered")
    }

    /// The half that keeps this from being a blunt `interrupt`: a reply the person is listening to belongs to
    /// nobody, and no answer may cut it.
    @Test("a SpeechCancelFrame leaves speech that is not its owner's alone")
    func speechCancelFrameLeavesOtherSpeechAlone() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let push = Push { _, _ in }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Here is what I found.", isMidSentence: false)),
            push: push
        )
        _ = await sink.process(SpeechCancelFrame(owner: "gate-1"), push: push)

        #expect(await player.cancelled == 0)
    }

    /// A permission question is asked, the person answers it, and every announcement due after that —
    /// including the answer to a lookup asked minutes later — is held forever.
    @Test("a cancelled permission prompt ends the speaking state, and a held announcement is spoken again")
    func cancelledPermissionPromptReleasesHeldAnnouncement() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let trace = TraceProcessor()

        actor StateLog {
            private(set) var states: [ConversationState] = []
            func record(_ state: ConversationState) { states.append(state) }
        }
        let log = StateLog()
        let tracePush = Push { frame, _ in
            if let state = (frame as? StateFrame)?.state { await log.record(state) }
        }
        // Only `speaker`'s DOWNSTREAM pushes ever reach `trace` in the real chain (`...chunker, speaker,
        // trace, outcomeGate`) — an upstream push travels the other way, toward the head, and never arrives.
        let sinkPush = Push { frame, direction in
            guard direction == .downstream else { return }
            _ = await trace.process(frame, push: tracePush)
        }

        // The question goes out exactly as `ConfirmationGate.openPermission` sends it: an ordinary owned
        // `TTSTextFrame`.
        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Allow? Say yes allow it, or no deny it.",
                                            isMidSentence: false), owner: "perm-1"),
            push: sinkPush
        )
        var states = await log.states
        #expect(states.last == .speaking, "the question itself must still open the speaking state")

        // The person answers "yes allow it" — or clicks Allow on the board, or on a notification, or the
        // two-minute clock runs out.
        _ = await sink.process(SpeechCancelFrame(owner: "perm-1"), push: sinkPush)

        states = await log.states
        #expect(states.last == .listening,
                "a cancelled permission prompt must return the state to .listening — got \(states)")

        // The practical consequence: an announcement arriving now is spoken immediately rather than held
        // against a state nothing will ever change again.
        var announcer = CompletionAnnouncer()
        let released = announcer.submit(
            .init(full: "The voice agent is a streaming frame pipeline.", id: nil),
            state: states.last!
        )
        #expect(released == ["The voice agent is a streaming frame pipeline."],
                "the announcement must be released, not held, once the state is really .listening")
    }

    // MARK: -: a cut reply is reported, and playback is reported per utterance

    /// Records every push with its direction, from whatever isolation the sink fires it on.
    actor PushLog {
        struct Entry { let frame: any Frame; let direction: Direction }
        private(set) var entries: [Entry] = []
        func record(_ frame: any Frame, _ direction: Direction) { entries.append(Entry(frame: frame, direction: direction)) }
        func directions<T: Frame>(of _: T.Type) -> [Direction] {
            entries.filter { $0.frame is T }.map(\.direction)
        }
    }

    /// The reply was opened by the model's own unowned sentence, the gate's question came behind it in the
    /// same session, and the gate's timeout cancelled the session through `SpeechCancelFrame(owner:)`.
    @Test("a SpeechCancelFrame that cuts the whole streaming reply pushes TTSStoppedFrame, even when the model's own words opened it")
    func aCutReplyIsReportedStopped() async {
        let player = StreamingRecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let log = PushLog()
        let push = Push { frame, direction in await log.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "I can look up the current status of PR 22.",
                                            isMidSentence: false)),
            push: push
        )
        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Shall I go ahead? Say yes go ahead, or no stop.",
                                            isMidSentence: false), owner: "gate-1"),
            push: push
        )
        _ = await sink.process(SpeechCancelFrame(owner: "gate-1"), push: push)

        #expect(await player.cancelled == 1, "the tail owner's cancel cuts the session")
        let stopped = await log.directions(of: TTSStoppedFrame.self)
        #expect(stopped.contains(.upstream) && stopped.contains(.downstream),
                "the reply ended by truncation, and both sides of this node need to know — got \(stopped)")
        #expect(stopped.count == 2)
    }

    // MARK: -: "spoken" means played

    /// The barge-in that cut the reply ten frames in then found the whole reply marked spoken and committed
    /// all of it to history as heard.
    @Test("a chunk counts as spoken when its audio starts, not when it is enqueued")
    func spokenTextFollowsTheFirstSampleNotTheEnqueue() async {
        // Blocks inside `play` after signalling `onStart`, so of three enqueued chunks exactly one has begun playing.
        let player = RecordingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let recorder = PushRecorder()
        let push = recordingPush(recorder)

        for text in ["One.", "Two.", "Three."] {
            _ = await sink.process(
                TTSTextFrame(chunk: SpeechChunk(text: text, isMidSentence: false)), push: push)
        }
        _ = await waitUntil(2) { await player.played.count == 1 }

        #expect(await player.played == ["One."])
        let spoken = await recorder.recorded.compactMap { ($0 as? SpokenTextFrame)?.text }
        #expect(spoken == ["One."],
                "only the chunk the device has started belongs in the spoken prefix, got \(spoken)")

        await player.release()
    }

    /// The other half of the same defect: `SpokenTextFrame` says "handed to the queue" and nothing upstream
    /// ever learns what was played.
    @Test("the queue's per-utterance playback report reaches upstream as an UtterancePlayedFrame")
    func playbackIsReportedUpstreamPerUtterance() async throws {
        let player = TaggedStreamingPlayer()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), history: nil)
        let log = PushLog()
        let push = Push { frame, direction in await log.record(frame, direction) }

        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "Shall I go ahead? Say yes go ahead, or no stop.",
                                            isMidSentence: false), owner: "gate-1"),
            push: push
        )
        let tag = try #require(await player.tags.first)
        #expect(tag.owner == "gate-1")

        await player.report(UtterancePlayback(tag: tag, outcome: .complete,
                                              framesGenerated: 40, framesPlayed: 40,
                                              chunksStarted: 1, chunkCount: 1))
        _ = await waitUntil(2) { await log.entries.contains { $0.frame is UtterancePlayedFrame } }

        let entries = await log.entries.filter { $0.frame is UtterancePlayedFrame }
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.direction == .upstream)
        let played = try #require(entry.frame as? UtterancePlayedFrame)
        #expect(played.playback.owner == "gate-1")
        #expect(played.playback.isComplete)
        #expect(played.playback.text.hasPrefix("Shall I go ahead?"))
    }
}

actor ParkedFlag {
    private(set) var value = false
    func set(_ v: Bool) { value = v }
}
