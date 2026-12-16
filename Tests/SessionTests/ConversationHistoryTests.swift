import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Decide
@testable import Stage
@testable import Compose
@testable import TestSupport

// Q9 (C5). `ConversationHistory`, `UserContextAggregator` and
// `AssistantContextAggregator` — the record of a conversation, and the two
// processors that write to it. The interesting failure mode is not "did it
// remember" but "did it remember the RIGHT thing on interruption": the
// assistant turn must be truncated to what was actually spoken, not what
// was generated, or the model's next reply references words the user never
// heard.

struct ConversationHistoryTests {

    // MARK: - `ConversationHistory` itself

    @Test("two completed turns become four messages in a request built from them")
    func twoTurnsProduceFourMessages() throws {
        var history = ConversationHistory()
        history.appendUser("what does the fact store do")
        history.appendAssistant("it holds facts extracted from your commits")
        history.appendUser("how big is it")
        history.appendAssistant("about four hundred kilobytes right now")

        #expect(history.messages.count == 4)

        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: VoiceContext.Assembled(prompt: "p", cacheablePrefixLength: 0, hasFacts: false),
            messages: history.messages
        )
        let data = try #require(request.body)
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try #require(body["messages"] as? [[String: Any]])

        #expect(messages.count == 4, "the request must carry every prior turn, not just the last one")
        #expect(messages[0]["role"] as? String == "user")
        #expect(messages[1]["role"] as? String == "assistant")
        #expect(messages[2]["content"] as? String == "how big is it")
        #expect(messages[3]["content"] as? String == "about four hundred kilobytes right now")
    }

    // MARK: - `UserContextAggregator`

    @Test("a whitespace-only transcript emits no request and adds nothing to history")
    func whitespaceOnlyTranscriptIsIgnored() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(TranscriptionFrame(text: "   \n\t  "))

        let messages = await store.messages
        #expect(messages.isEmpty, "no history entry for a transcript with no words")

        let allTypes = await scripted.allTypes()
        let sawRequest = allTypes.flatMap { $0 }.contains { $0 == "LLMRequestFrame" }
        #expect(!sawRequest, "no LLMRequestFrame for a transcript with no words")
    }

    @Test("TranscriptionFrame is still observable downstream of the user aggregator")
    func transcriptionFrameStillReachesConfirmationGate() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(TranscriptionFrame(text: "dispatch that"))

        // Node 1 is one hop downstream of the user aggregator (node 0) —
        // where `ConfirmationGate` (Q10) will actually sit.
        let downstreamTypes = await scripted.types(at: 1)
        #expect(downstreamTypes.contains("TranscriptionFrame"),
                "ConfirmationGate needs every TranscriptionFrame, not a filtered subset")
    }

    @Test("a non-empty transcript appends to history and emits a request carrying it")
    func nonEmptyTranscriptAppendsAndEmitsRequest() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(TranscriptionFrame(text: "what changed today"))

        let messages = await store.messages
        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.text == "what changed today")

        let downstreamTypes = await scripted.types(at: 1)
        let requests = downstreamTypes.filter { $0 == "LLMRequestFrame" }
        #expect(requests.count == 1)
    }

    @Test("the final transcript operation ID reaches the model request")
    func transcriptOperationIDReachesRequest() async {
        let operationID = UUID(uuidString: "B038673B-42E0-47BD-BAD5-27FFB72529CB")!
        let scripted = await ScriptedPipeline.make([
            UserContextAggregator(store: ConversationHistoryStore()), PassThroughProcessor()
        ])
        await scripted.push(TranscriptionFrame(text: "use Opus", operationID: operationID))
        let requests = await scripted.tail.frames.compactMap { $0 as? LLMRequestFrame }
        #expect(requests.count == 1)
        #expect(requests.first?.operationID == operationID)
    }

    // MARK: - A turn that did not come from the microphone (VOI-28)

    /// Clicks are turns. A click on an island is a user message like any
    /// other — same history, same request — and the ONLY thing that makes it
    /// different is that no microphone was involved, which is exactly why it
    /// is not a `TranscriptionFrame` (see `UserTurnFrame`).
    @Test("a user turn appends to history and emits a request, exactly as a transcript does")
    func userTurnAppendsAndEmitsRequest() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(UserTurnFrame(text: "Why Forking the parent?", context: nil, source: .typed))

        let messages = await store.messages
        #expect(messages.count == 1)
        #expect(messages.first?.role == .user)
        #expect(messages.first?.text == "Why Forking the parent?")

        let downstreamTypes = await scripted.types(at: 1)
        #expect(downstreamTypes.filter { $0 == "LLMRequestFrame" }.count == 1)
        #expect(downstreamTypes.contains("UserTurnFrame"),
                "ConfirmationGate needs every UserTurnFrame, not a filtered subset")
    }

    @Test("a whitespace-only user turn emits no request and adds nothing to history")
    func whitespaceOnlyUserTurnIsIgnored() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(UserTurnFrame(text: "  \n\t ", context: "a document nobody asked about", source: .typed))

        let messages = await store.messages
        #expect(messages.isEmpty, "no history entry for a click with no question in it")

        let allTypes = await scripted.allTypes()
        #expect(!allTypes.flatMap { $0 }.contains { $0 == "LLMRequestFrame" })
    }

    /// The whole reason the frame carries a `context` at all: the voice model
    /// has never seen the island that was clicked, so the question alone
    /// ("Why Forking the parent?") has no antecedent — the same defect
    /// `UserContextAggregator` exists for, one level up.
    @Test("a clicked island's document travels with the question, labelled")
    func userTurnCarriesTheIslandContext() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.make([userAgg])

        await scripted.push(UserTurnFrame(
            text: "Why Forking the parent?",
            context: "Each look-up forks the parent session.", source: .typed))

        let text = await store.messages.first?.text
        #expect(text?.hasPrefix("Why Forking the parent?") == true,
                "the question the person asked comes first — the context is the footnote")
        #expect(text?.contains("Each look-up forks the parent session.") == true)
        #expect(text?.contains("clicked") == true,
                "the model must be told this block is the island that was clicked, not more of the question")
        #expect(text == UserContextAggregator.userMessage(
            text: "Why Forking the parent?", context: "Each look-up forks the parent session."
        ), "one framing, in one place")
    }

    // MARK: - `SpokenReplyHistory` — the truncation itself

    @Test("an uninterrupted reply commits the full generated text")
    func uninterruptedReplyCommitsFullText() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(LLMTextFrame(delta: "the fact store "))
        await scripted.push(LLMTextFrame(delta: "holds extracted facts."))
        await scripted.push(LLMResponseEndFrame(stopReason: nil))
        // The commit point is PLAYBACK's end, not generation's — see
        // `AssistantContextAggregator`'s header. In production `SpeakerSink`
        // pushes this upstream once every chunk of the reply has reached the
        // speaker; a test that omits it is asserting that generation alone
        // commits, which is the defect, not the contract.
        await scripted.push(TTSStoppedFrame())

        let messages = await store.messages
        #expect(messages.count == 1)
        #expect(messages.first?.role == .assistant)
        #expect(messages.first?.text == "the fact store holds extracted facts.")
    }

    /// **The gap the suite above could not see.**
    ///
    /// `interruptedReplyCommitsOnlyWhatWasSpoken` interrupts BEFORE the end
    /// frame, so it never exercises the window that actually loses the
    /// guarantee: the LLM finishes generating well before the speaker has
    /// been handed the last chunk, because every node between them is an
    /// actor with its own queue. `AssistantContextAggregator` sits upstream
    /// of the chunker and the speaker, so it reaches `LLMResponseEndFrame`
    /// while `SpokenTextFrame`s for the tail are still in flight.
    ///
    /// Committing there records what the model GENERATED. A barge-in a
    /// moment later then finds the turn already committed, and the history
    /// the model reads on its next turn contains sentences that never left
    /// the speaker — the precise "as I mentioned" failure the truncation
    /// design exists to prevent.
    @Test("generation ends while the speaker is still behind — an interruption commits only what was spoken")
    func endOfGenerationIsNotEndOfPlayback() async {
        let store = ConversationHistoryStore()
        let scripted = await ScriptedPipeline.replyHistory(store)

        await scripted.push(LLMTextFrame(delta: "First sentence. "))
        await scripted.push(LLMTextFrame(delta: "Second sentence. "))
        await scripted.push(LLMTextFrame(delta: "Third sentence."))
        // One chunk has reached the speaker. The other two are still queued
        // between this node and the tail.
        await scripted.push(SpokenTextFrame(text: "First sentence. "))
        // VOI-174: playback, not queue admission, is what "spoken" means, and
        // a reply cut before 13 frames (1.04 s) commits nothing at all. One
        // sentence played out in full is well over that.
        await scripted.push(UtterancePlayedFrame(playback: UtterancePlayback(
            tag: UtteranceTag(id: 1, owner: nil, text: "First sentence. "),
            outcome: .complete, framesGenerated: 20, framesPlayed: 20)))
        // The model is done writing. Nothing about that says the listener
        // has heard the rest, and NO `TTSStoppedFrame` has come back.
        await scripted.push(LLMResponseEndFrame(stopReason: nil))

        await scripted.pipeline.interrupt(reason: .bargeIn)
        await scripted.settle()

        let messages = await store.messages
        #expect(messages.map(\.text) == ["First sentence. [not heard from here] Second sentence. Third sentence."],
                """
                history must reconcile against playback, not generation — \
                two sentences that never left the speaker were committed; \
                got \(messages.map(\.text))
                """)
    }

    @Test("three chunks generated, one spoken, then interrupted — history holds only the spoken chunk")
    func interruptedReplyCommitsOnlyWhatWasSpoken() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        // The model generates three sentences...
        await scripted.push(LLMTextFrame(delta: "First sentence. "))
        await scripted.push(LLMTextFrame(delta: "Second sentence. "))
        await scripted.push(LLMTextFrame(delta: "Third sentence."))
        // ...but the speaker only got through the first before the user
        // talked over it (`SpokenTextFrame` travels upstream in production;
        // this node only switches on frame type, so pushing it downstream
        // through the head is an equivalent, simpler way to reach it here).
        await scripted.push(SpokenTextFrame(text: "First sentence. "))
        // VOI-174: playback, not queue admission, is what "spoken" means, and
        // a reply cut before 13 frames (1.04 s) commits nothing at all. One
        // sentence played out in full is well over that.
        await scripted.push(UtterancePlayedFrame(playback: UtterancePlayback(
            tag: UtteranceTag(id: 1, owner: nil, text: "First sentence. "),
            outcome: .complete, framesGenerated: 20, framesPlayed: 20)))

        await scripted.pipeline.interrupt(reason: .bargeIn)
        await scripted.settle()

        let messages = await store.messages
        #expect(messages.count == 1, "exactly one assistant turn, not zero and not three")
        #expect(messages.first?.role == .assistant)
        #expect(messages.first?.text == "First sentence. [not heard from here] Second sentence. Third sentence.",
                "the model must be told only what the user actually heard")
    }

    @Test("a barge-in before the agent said anything commits the reply marked unheard from its start")
    func interruptionBeforeAnySpeechCommitsNothing() async {
        let store = ConversationHistoryStore()
        let userAgg = UserContextAggregator(store: store)
        let scripted = await ScriptedPipeline.replyHistory(store, before: [userAgg])

        await scripted.push(LLMTextFrame(delta: "Not yet spoken."))
        await scripted.pipeline.interrupt(reason: .bargeIn)
        await scripted.settle()

        let messages = await store.messages
        #expect(messages.map(\.text) == ["[not heard from here] Not yet spoken."], "got \(messages.map(\.text))")
    }

    // MARK: - The hazard: a `process` call resuming after `interrupted`

    /// `FrameProcessor`'s doc comment (`FramePipeline.swift`) names
    /// `AssistantContextAggregator` directly: `interrupted(push:)` runs
    /// NESTED inside the old turn's still-open `process()`, because an
    /// interruption cannot wait for the delivery it interrupts. The epoch
    /// protects the frame graph — nothing the resumed delivery pushes
    /// reaches anywhere — but it does not protect this actor's own state,
    /// which is exactly what this test constructs directly rather than
    /// trusting the argument in the type's doc comment.
    ///
    /// The shape: park a `process(LLMResponseEndFrame)` delivery mid-`await`
    /// (on its own push, via a controllable `Push` — the same "await a
    /// continuation, never a lock" shape every parking double in
    /// `ScriptedPipeline` uses), run `interrupted(push:)` while it is
    /// parked, then release it. If the resumed delivery could still touch
    /// the buffer `interrupted` already reset, history would end up with
    /// two entries, or a corrupted one. It must end up with exactly one.
    @Test("a process call resuming after interrupted cannot corrupt the already-committed turn")
    func lateResumingProcessCannotCorruptAfterInterruption() async throws {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let noop = Push { _, _ in }

        // Content for the turn that is about to complete normally.
        _ = await aggregator.process(LLMTextFrame(delta: "chunk-one"), push: noop)
        await replies.observe(SpokenTextFrame(text: "chunk-one"))
        await replies.observe(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: UtteranceTag(id: 1, owner: nil, text: "chunk-one"),
                outcome: .complete, framesGenerated: 20, framesPlayed: 20)))

        let gate = ParkGate()
        let parkedPush = Push { _, _ in await gate.parkUntilReleased() }

        // The OLD turn's still-open `process`: it commits synchronously
        // (history gets "chunk-one" before this line even suspends), then
        // suspends on its own push.
        let inFlight = Task {
            await aggregator.process(LLMResponseEndFrame(stopReason: nil), push: parkedPush)
        }

        // BOUNDED (harness defect, wave-1 review). `waitUntilParked` used to
        // spin forever, and the continuation it waits on is released from
        // inside the very code under test — so a defect in
        // `AssistantContextAggregator.process` made this suite HANG at 120s
        // instead of going red, which reads as an environment problem rather
        // than as a caught defect. `FramePipeline.swift` names this exact
        // hazard about `waitForConsumer` ("a hung suite instead of a red
        // one"); it had since grown into a test.
        let parked = await gate.waitUntilParked(timeout: 5)
        try #require(parked, "the delivery never reached its push — process() did not run the commit path at all")

        // While that delivery is suspended, the interruption arrives — the
        // exact ordering the engine's doc names.
        await replies.interrupted(reason: .bargeIn)

        // Release the parked delivery; let it run to completion.
        await gate.release()
        _ = await inFlight.value

        let messages = await store.messages
        #expect(messages.count == 1, "the resumed delivery must not add a second, corrupt entry")
        #expect(messages.first?.text == "chunk-one")
        #expect(messages.first?.role == .assistant)

        // The subject, made visible (harness defect, wave-1 review).
        //
        // Everything above is satisfied by an `interrupted(push:)` that does
        // NOTHING — stubbing it to a no-op left this test green, so the test
        // named for the corruption hazard could not distinguish "the reset
        // worked" from "the reset never ran", and the report claiming it
        // pinned that hazard was crediting the wrong test.
        //
        // What only a real `interrupted` can do is commit the NEXT turn's
        // spoken text when that turn is cut off before its end frame. Same
        // aggregator, same race just survived, one turn later.
        _ = await aggregator.process(LLMTextFrame(delta: "second, generated in full."), push: noop)
        await replies.observe(SpokenTextFrame(text: "second, "))
        await replies.observe(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: UtteranceTag(id: 2, owner: nil, text: "second, "),
                outcome: .complete, framesGenerated: 20, framesPlayed: 20)))
        await replies.interrupted(reason: .bargeIn)

        let afterSecondTurn = await store.messages
        #expect(afterSecondTurn.map(\.text) == ["chunk-one", "second, [not heard from here] generated in full."],
                "the interruption must commit what was PLAYED of the second turn — an inert reset commits nothing, got \(afterSecondTurn.map(\.text))")
    }


    // MARK: - VOI-174: the one-second rule, and the merge

    /// The 12:36 run of `/tmp/post-baseline-v13.log`. The end-of-utterance
    /// model committed "…what changes should we do and how would that" on a
    /// pause; the model answered the half; the rest of the sentence arrived
    /// 0.2 s later as a barge-in that cut the reply at `UTTERANCE #19 PLAYED
    /// 10/28 frames`. Journal row 4569 then stored the full reply as heard.
    @Test("a reply cut before a second of audio is marked unheard from its start, and the next thing the person says joins the turn that caused it")
    func anInterruptionUnderASecondCommitsNothingAndMergesTheUserTurn() async {
        let store = ConversationHistoryStore()
        let assistant = SpokenReplyHistory(store: store)
        let user = UserContextAggregator(store: store)
        let noop = Push { _, _ in }

        _ = await user.process(
            TranscriptionFrame(text: "what changes should we do and how would that"),
            push: noop)
        await assistant.observe(LLMTextFrame(delta: "That depends on which part of the pipeline you mean."))
        await assistant.observe(SpokenTextFrame(text: "That depends on which part of the pipeline you mean."))
        // Ten 80 ms frames — 0.8 s, the log's own number.
        await assistant.observe(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: UtteranceTag(id: 19, owner: nil,
                                  text: "That depends on which part of the pipeline you mean."),
                outcome: .cut, framesGenerated: 28, framesPlayed: 10)))

        await assistant.interrupted(reason: .bargeIn)

        #expect(await store.messages.last?.text
                == "[not heard from here] That depends on which part of the pipeline you mean.",
                "under a second of audio is a false start, not something the person heard")
        #expect(await assistant.lastInterruptionHeard == "")

        _ = await user.process(
            TranscriptionFrame(text: "what changes need to occur what i really"),
            push: noop)

        let messages = await store.messages
        #expect(messages.map(\.role) == [.user, .assistant],
                "the two halves of one sentence are one turn, got \(messages.map(\.role))")
        #expect(messages.first?.text
                == "what changes should we do and how would that what changes need to occur what i really")
    }

    @Test("a reply cut after more than a second commits the whole reply, marked where the played prefix ends")
    func anInterruptionOverThresholdCommitsThePlayedPrefix() async {
        let store = ConversationHistoryStore()
        let assistant = SpokenReplyHistory(store: store)
        let user = UserContextAggregator(store: store)
        let noop = Push { _, _ in }

        _ = await user.process(TranscriptionFrame(text: "what is the seed budget"),
                               push: noop)
        await assistant.observe(LLMTextFrame(delta: "The seed budget is fifty. It has not moved since August."))
        await assistant.observe(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: UtteranceTag(id: 1, owner: nil, text: "The seed budget is fifty. "),
                outcome: .complete, framesGenerated: 20, framesPlayed: 20)))
        // Half of the second sentence's audio reached the device.
        await assistant.observe(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: UtteranceTag(id: 2, owner: nil, text: "It has not moved since August."),
                outcome: .cut, framesGenerated: 20, framesPlayed: 10)))

        await assistant.interrupted(reason: .bargeIn)

        let messages = await store.messages
        #expect(messages.count == 2)
        #expect(messages.last?.role == .assistant)
        #expect(messages.last?.text == "The seed budget is fifty. It has not [not heard from here] moved since August.",
                "the prefix is the cut estimate, and the marker says the turn stopped rather than ended — got \(messages.last?.text ?? "nothing")")
        #expect(await assistant.lastInterruptionHeard == messages.last?.text)

        // No merge: the person heard the answer and answered it.
        _ = await user.process(TranscriptionFrame(text: "and the burn rate"), push: noop)
        #expect(await store.messages.map(\.text).last == "and the burn rate")
    }

    // MARK: - Bicycle: heard text from played time

    @Test("a Bicycle reply cut before two seconds records the heard prefix and joins the user continuation")
    func aBicycleInterruptionRecordsHeardPrefixAndPlayedTime() async {
        let store = ConversationHistoryStore()
        let text = "The quick brown fox jumps over the lazy dog."
        let cut = SpeechQueue.InterruptedSpeech(kind: .reply, playbacks: [
            UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: text), outcome: .cut,
                              framesGenerated: 50, framesPlayed: 13,
                              heard: HeardEstimate(playedSeconds: 1.04, text: "The quick")),
        ])
        let assistant = SpokenReplyHistory(store: store, interruptedSpeech: { cut })
        let user = UserContextAggregator(store: store)
        let noop = Push { _, _ in }

        _ = await user.process(TranscriptionFrame(text: "tell me about the fox"), push: noop)
        await assistant.observe(LLMTextFrame(delta: text))
        await assistant.observe(SpokenTextFrame(text: text))

        await assistant.interrupted(reason: .bargeIn)

        let messages = await store.messages
        #expect(messages.map(\.role) == [.user, .assistant])
        #expect(messages.last?.text == "The quick [not heard from here] brown fox jumps over the lazy dog.",
                "got \(messages.last?.text ?? "nothing")")

        _ = await user.process(TranscriptionFrame(text: "wait, which fox"), push: noop)
        let after = await store.messages
        #expect(after.map(\.role) == [.user, .assistant])
        #expect(after.first?.text == "tell me about the fox wait, which fox")
    }

    @Test("a Bicycle reply cut under 0.3 s is a false start: marked unheard from its start, the next words join the turn")
    func aBicycleInterruptionUnderAThirdOfASecondIsAFalseStart() async {
        let store = ConversationHistoryStore()
        let cut = SpeechQueue.InterruptedSpeech(kind: .reply, playbacks: [
            UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: "Sure."), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 3,
                              heard: HeardEstimate(playedSeconds: 0.2, text: "")),
        ])
        let assistant = SpokenReplyHistory(store: store, interruptedSpeech: { cut })
        let user = UserContextAggregator(store: store)
        let noop = Push { _, _ in }

        _ = await user.process(TranscriptionFrame(text: "what should we"), push: noop)
        await assistant.observe(LLMTextFrame(delta: "Sure."))
        await assistant.interrupted(reason: .bargeIn)
        _ = await user.process(TranscriptionFrame(text: "change next"), push: noop)

        let messages = await store.messages
        #expect(messages.map(\.text) == ["what should we change next", "[not heard from here] Sure."])
    }

    @Test("an interrupted announcement is recorded as what was heard of it, and the person's words stay their own turn")
    func anInterruptedAnnouncementRecordsItsHeardPrefix() async {
        let store = ConversationHistoryStore()
        let line = "The explanation for the pipeline is on the board now."
        let cut = SpeechQueue.InterruptedSpeech(kind: .announcement, playbacks: [
            UtterancePlayback(tag: UtteranceTag(id: 7, owner: nil, text: line), outcome: .cut,
                              framesGenerated: 40, framesPlayed: 15,
                              heard: HeardEstimate(playedSeconds: 1.2, text: "The explanation for")),
        ])
        let assistant = SpokenReplyHistory(store: store, interruptedSpeech: { cut })
        let user = UserContextAggregator(store: store)
        let noop = Push { _, _ in }

        _ = await user.process(TranscriptionFrame(text: "explain the pipeline"), push: noop)
        await assistant.observe(LLMTextFrame(delta: "I'll put it on the board."))
        await assistant.observe(TTSStoppedFrame())
        await store.appendAgent("[Canvas] " + line)

        await assistant.interrupted(reason: .bargeIn)
        _ = await user.process(TranscriptionFrame(text: "actually skip that"), push: noop)

        let texts = await store.messages.map(\.text)
        #expect(texts.contains("[Canvas] The explanation for… [interrupted after 1.2 s]"),
                "got \(texts)")
        #expect(!texts.contains("[Canvas] " + line))
        #expect(texts.last == "actually skip that", "never merged into the earlier turn")
    }

    // MARK: - I3: a failed turn is not an answered one

    @Test("an LLM failure's end frame commits the partial text but reports no outcome of its own")
    func anErrorEndFrameCommitsTextWithoutClaimingTheTurnWasAnswered() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let recorder = OutcomeRecorder()
        let push = Push { frame, _ in await recorder.record(frame) }

        _ = await aggregator.process(LLMTextFrame(delta: "the fact store hol"), push: push)
        // Ruling B-11: `LLMProcessor` emits this end frame on every failure
        // path so the chunker downstream still flushes what it had — and
        // then emits `OutcomeFrame(.failed(reason))` itself. §3.4b gives that
        // row to Q6 alone.
        _ = await aggregator.process(LLMResponseEndFrame(stopReason: "error"), push: push)
        // `SpeakerSink` emits this from the SAME end frame on every path,
        // failures included, so the partial reply still commits — it is the
        // commit POINT that moved to playback, not the commit itself.
        await replies.observe(TTSStoppedFrame())

        #expect(await recorder.outcomeCount == 0,
                "a turn the LLM failed is reported by the LLM, not answered by this node as well (I3)")

        // The text is still committed: the user heard whatever was spoken
        // before the stream died, and the model must be told what the user
        // heard. It is the OUTCOME that is not this node's on this path.
        #expect(await store.messages.map(\.text) == ["the fact store hol"])
    }

    @Test("an ordinary end frame still reports the turn as answered")
    func anOrdinaryEndFrameStillAnswers() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let recorder = OutcomeRecorder()
        let push = Push { frame, _ in await recorder.record(frame) }

        _ = await aggregator.process(LLMTextFrame(delta: "done."), push: push)
        _ = await aggregator.process(LLMResponseEndFrame(stopReason: nil), push: push)

        // The positive control for the test above: the suppression is keyed
        // to `stopReason`, not to this node having stopped emitting.
        #expect(await recorder.outcomeCount == 1)
    }

    @Test("a tool call that is not the dispatch tool still reports an outcome")
    func aNonDispatchToolCallStillReportsAnOutcome() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let recorder = OutcomeRecorder()
        let push = Push { frame, _ in await recorder.record(frame) }

        _ = await aggregator.process(LLMTextFrame(delta: "looking."), push: push)
        // Deferring to `ConfirmationGate`/`DispatchSink` is only correct for
        // the tool those two handle. Any other name has no second owner, and
        // suppressing here left the turn with NO outcome at all — I3's
        // under-firing half.
        _ = await aggregator.process(ToolCallFrame(name: "some_other_tool", input: [:]), push: push)
        _ = await aggregator.process(LLMResponseEndFrame(stopReason: nil), push: push)

        #expect(await recorder.outcomeCount == 1,
                "no other processor owns this turn's outcome, so this one must report it")
    }

    @Test("a dispatch tool call defers the outcome to the confirmation path")
    func aDispatchToolCallDefersTheOutcome() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let recorder = OutcomeRecorder()
        let push = Push { frame, _ in await recorder.record(frame) }

        _ = await aggregator.process(LLMTextFrame(delta: "shall I?"), push: push)
        _ = await aggregator.process(
            ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "fix it"]), push: push)
        _ = await aggregator.process(LLMResponseEndFrame(stopReason: nil), push: push)

        // The negative control for the test above: `ConfirmationGate` resolves
        // this turn and `DispatchSink` reports it, so a second outcome here
        // would be I3's over-firing half.
        #expect(await recorder.outcomeCount == 0)
    }
}

/// Counts `OutcomeFrame`s a processor pushed, without a pipeline.
actor OutcomeRecorder {
    private(set) var outcomes: [TurnOutcome] = []
    func record(_ frame: any Frame) {
        if let outcome = frame as? OutcomeFrame { outcomes.append(outcome.outcome) }
    }
    var outcomeCount: Int { outcomes.count }
}

/// A continuation-based gate for `lateResumingProcessCannotCorruptAfterInterruption`.
/// Parks on `await`, never a lock — the same constraint every `FrameProcessor`
/// conformer is under (`FramePipeline.swift`), because a semaphore here would
/// hold this actor's executor across the pause instead of releasing it, and
/// the surrounding test could never observe "parked" from outside.
actor ParkGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isParked = false

    func parkUntilReleased() async {
        isParked = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    /// **Bounded**, and it must stay bounded. This continuation is released
    /// from inside the code the test exists to check, so an unbounded wait
    /// turns a defect in that code into a hung suite rather than a red one —
    /// and a hung suite reads as an environment problem, which is how a
    /// caught defect gets filed as flakiness.
    func waitUntilParked(timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !isParked, Date() < deadline {
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return isParked
    }

    func release() {
        continuation?.resume()
        continuation = nil
    }
}
