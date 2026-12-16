import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import TestSupport

// The last thing Canvas said before the user pressed Stop was never committed to history.

@Suite("Pipeline.stop() interrupts before it stops")
struct PipelineStopCommitsTests {

    @Test("every node receives a .stopped interruption before the StopFrame")
    func stopInterruptsEveryNode() async {
        let scripted = await ScriptedPipeline.passThrough(4)
        await scripted.pipeline.stop()
        // `interrupted` is refused once a node is stopped, so a count of 1 on every node proves the
        // interruption arrived BEFORE StopFrame.
        let counts = await scripted.interruptionCounts()
        #expect(counts == [1, 1, 1, 1])
    }

    @Test("a reply that was spoken but never TTSStopped is committed on stop — the v35 bug")
    func spokenReplyIsCommittedOnStop() async {
        let store = ConversationHistoryStore()
        let scripted = await ScriptedPipeline.replyHistory(store)

        // The reply as the log showed it: generated to completion, every sentence handed to the speaker — and
        // then NO TTSStoppedFrame.
        await scripted.push(LLMResponseStartFrame())
        await scripted.push(LLMTextFrame(delta: "Right now you've got the dispatch half pending."))
        await scripted.push(LLMResponseEndFrame(stopReason: "none"))
        await scripted.push(SpokenTextFrame(text: "Right now you've got the dispatch half pending."))

        await scripted.pipeline.stop()

        let messages = await store.messages
        #expect(messages.map(\.text) == ["Right now you've got the dispatch half pending."])
        #expect(messages.first?.role == .assistant)
    }

    @Test("stop() after a normally-completed reply does not commit it twice")
    func noDoubleCommit() async {
        let store = ConversationHistoryStore()
        let scripted = await ScriptedPipeline.replyHistory(store)

        await scripted.push(LLMResponseStartFrame())
        await scripted.push(LLMTextFrame(delta: "Done."))
        await scripted.push(LLMResponseEndFrame(stopReason: "none"))
        await scripted.push(SpokenTextFrame(text: "Done."))
        await scripted.push(TTSStoppedFrame())      // the normal commit point

        await scripted.pipeline.stop()

        #expect(await store.messages.count == 1)
    }
}
