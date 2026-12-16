import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import TestSupport

// E1: the reply's history commit moved from `AssistantContextAggregator` to the speaker side.
@Suite("The speaker commits the reply")
struct SpeakerCommitsHistoryTests {
    typealias Rig = HeldNudgeFixRoundTests.Rig

    private static func text(_ text: String) -> TTSTextFrame { HeldNudgeFixRoundTests.text(text) }

    @Test("a reply that plays to its end is written once, by the speaker, at its stop")
    func playedReplyCommitsOnceAtTheSpeakersStop() async {
        let rig = Rig()
        await rig.store.appendUser("what is the seed budget")
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Fifty thousand. It has not moved."))
        await rig.send(Self.text("Fifty thousand."))
        await rig.send(Self.text("It has not moved."))
        await rig.end()
        // The model has finished; nothing has played.
        #expect(await rig.assistantRows.isEmpty)

        rig.player.playOut(frames: 20)
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        // Committed before the stop went upstream: no wait needed.
        #expect(await rig.store.messages.map(\.role) == [.user, .assistant])
        #expect(await rig.assistantRows == ["Fifty thousand. It has not moved."])

        // A later stop of the conversation does not write it again.
        await rig.sink.interrupted(reason: .stopped, push: rig.push)
        #expect(await rig.assistantRows == ["Fifty thousand. It has not moved."])
    }

    @Test("a barge-in through the speaker writes the whole reply, marked where it was cut")
    func bargeInThroughTheSpeakerCommitsTheMarkedReply() async {
        let rig = Rig()
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "First part. Second part."))
        await rig.send(Self.text("First part."))
        await rig.send(Self.text("Second part."))
        rig.player.report(first: 1, frames: 20)
        _ = await waitUntil(2) { await rig.recorder.count(UtterancePlayedFrame.self, .upstream) == 1 }

        await rig.sink.interrupted(reason: .bargeIn, push: rig.push)

        #expect(await rig.assistantRows == ["First part. [not heard from here] Second part."])
        #expect(await rig.replies.lastInterruptionHeard == "First part. [not heard from here] Second part.")
    }

    @Test("the aggregator alone writes nothing: a stop that reaches it is not a commit")
    func aggregatorAloneCommitsNothing() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(replies: replies)
        let noop = Push { _, _ in }
        _ = await aggregator.process(LLMResponseStartFrame(), push: noop)
        _ = await aggregator.process(LLMTextFrame(delta: "Done."), push: noop)
        _ = await aggregator.process(LLMResponseEndFrame(stopReason: nil), push: noop)
        _ = await aggregator.process(SpokenTextFrame(text: "Done."), push: noop)
        _ = await aggregator.process(TTSStoppedFrame(), push: noop)
        await aggregator.interrupted(reason: .stopped, push: noop)
        let messages = await store.messages
        #expect(messages.isEmpty, "got \(messages.map(\.text))")
    }
}

// The trace stage, behind the speaker, times a reply's first audio.
@Suite("First audio reaches the tail")
struct SpeechStartedDownstreamTests {
    @Test("a reply's first chunk starting to play sends SpeechStartedFrame both ways")
    func firstAudioGoesDownstream() async {
        let rig = HeldNudgeFixRoundTests.Rig()
        await rig.model(LLMResponseStartFrame())
        await rig.send(HeldNudgeFixRoundTests.text("Hello there."))
        #expect(await waitUntil(2) { await rig.recorder.count(SpeechStartedFrame.self, .downstream) == 1 })
        #expect(await rig.recorder.count(SpeechStartedFrame.self, .upstream) == 1)
    }
}

@Suite("Reply boxes")
struct ReplyBoxTests {
    actor Outcomes {
        private(set) var answered: [String] = []
        func record(_ frame: any Frame) {
            if let outcome = frame as? OutcomeFrame, case let .answered(reply) = outcome.outcome {
                answered.append(reply.text)
            }
        }
    }

    /// Reply N has been written and is still playing when the next turn (a typed message, an island click)
    /// brings reply N+1.
    private static func twoReplies(_ replies: SpokenReplyHistory, outcomes: Outcomes,
                                   first: String, played: UtterancePlayback? = nil) async {
        let aggregator = AssistantContextAggregator(replies: replies)
        let push = Push { frame, _ in await outcomes.record(frame) }
        for frame: any Frame in [LLMResponseStartFrame(), LLMTextFrame(delta: first),
                                 LLMResponseEndFrame(stopReason: nil)] {
            _ = await aggregator.process(frame, push: push)
        }
        await replies.observe(SpokenTextFrame(text: first))
        if let played { await replies.observe(UtterancePlayedFrame(playback: played)) }
        for frame: any Frame in [LLMResponseStartFrame(), LLMTextFrame(delta: "Answer two."),
                                 LLMResponseEndFrame(stopReason: nil)] {
            _ = await aggregator.process(frame, push: push)
        }
    }

    @Test("1: two replies with no interruption between them are two rows, in order, both answered")
    func twoRepliesWithoutInterruption() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let outcomes = Outcomes()
        await Self.twoReplies(replies, outcomes: outcomes, first: "Answer one.")
        // The speaker stops N, then plays and stops N+1.
        await replies.observe(TTSStoppedFrame(playedSeconds: 1))
        await replies.observe(SpokenTextFrame(text: "Answer two."))
        await replies.observe(TTSStoppedFrame(playedSeconds: 1))

        #expect(await store.messages.map(\.text) == ["Answer one.", "Answer two."])
        #expect(await outcomes.answered == ["Answer one.", "Answer two."])
    }

    @Test("1: a barge-in while N drains stores N with the marker, and N+1, never played, marked from its start")
    func bargeInDuringTheDrainMarksN() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { nil })
        let outcomes = Outcomes()
        await Self.twoReplies(replies, outcomes: outcomes, first: "First sentence. Second sentence.",
                              played: UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: "First sentence. "),
                                                        outcome: .complete, framesGenerated: 20, framesPlayed: 20))
        await replies.interrupted(reason: .bargeIn)

        #expect(await store.messages.map(\.text)
                == ["First sentence. [not heard from here] Second sentence.", "[not heard from here] Answer two."])
    }

    actor Gate {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var parked = false
        func park() async { parked = true; await withCheckedContinuation { waiting = $0 } }
        func release() { waiting?.resume(); waiting = nil }
    }

    @Test("7a: a report that lands while a commit is waiting goes to the next reply")
    func reportDuringACommitGoesToTheNextBox() async {
        let store = ConversationHistoryStore()
        let gate = Gate()
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { await gate.park(); return nil })
        await replies.observe(LLMTextFrame(delta: "First."))
        let commit = Task { await replies.interrupted(reason: .superseded) }
        _ = await waitUntil(2) { await gate.parked }
        await replies.observe(LLMTextFrame(delta: "Second."))
        await replies.observe(SpokenTextFrame(text: "Second."))
        await gate.release()
        await commit.value
        await replies.observe(TTSStoppedFrame())

        #expect(await store.messages.map(\.text) == ["[not heard from here] First.", "Second."])
    }

    @Test("7b: a played report the device delivers after a barge-in is ignored")
    func lateReportAfterBargeInIsIgnored() async {
        let rig = SpeakerCommitsHistoryTests.Rig(HeldNudgeFixRoundTests.FixPlayer(keepsReportsOnCancel: true))
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Late one."))
        await rig.send(HeldNudgeFixRoundTests.text("Late one."))
        await rig.sink.interrupted(reason: .bargeIn, push: rig.push)
        #expect(await rig.assistantRows == ["[not heard from here] Late one."])

        // The cut chunk's report arrives now, complete.
        rig.player.report(first: 1, frames: 40)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await rig.recorder.count(UtterancePlayedFrame.self, .upstream) == 0)

        // The next reply is not touched by it.
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Next one."))
        await rig.send(HeldNudgeFixRoundTests.text("Next one."))
        await rig.sink.interrupted(reason: .bargeIn, push: rig.push)
        #expect(await rig.assistantRows == ["[not heard from here] Late one.", "[not heard from here] Next one."])
    }
}

extension ReplyBoxTests {
    @Test("6: with no speaker in the chain, a cut reply is still written, marked unheard")
    func speakerlessChainCommitsOnInterruption() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let rig = await ScriptedPipeline.make([UserContextAggregator(store: store),
                                               AssistantContextAggregator(replies: replies),
                                               SpeakerlessReplyCommit(replies: replies)])
        await rig.push(TranscriptionFrame(text: "first question"))
        await rig.push(LLMTextFrame(delta: "An answer."))
        await rig.pipeline.interrupt(reason: .bargeIn)
        await rig.settle()
        #expect(await store.messages.map(\.text) == ["first question", "[not heard from here] An answer."])
    }
}
