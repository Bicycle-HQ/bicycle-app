import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import Stage
@testable import TestSupport

// A turn that calls the brief tool is owned by the gate/sink pair, not by `AssistantContextAggregator`.

@Suite("send_to_session turns")
struct LookupTurnTests {

    @Test("the aggregator emits no .answered for a sent brief — the sink owns its outcome")
    func aggregatorDefersForLookUp() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let sp = await ScriptedPipeline.make(
            [AssistantContextAggregator(replies: replies), PlaybackReports(replies)],
            names: ["aggregator", "tail"]
        )
        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "Let me check who calls that."))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "callers of ProcessRunner"]))
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        await sp.settle()

        let tail = await sp.frames(at: 1)
        #expect(!tail.contains { $0 is OutcomeFrame }, "an outcome here would double I3 with the sink's")
    }

    @Test("the model's sentence before a sent brief is still committed to history")
    func preambleIsCommitted() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store)
        let sp = await ScriptedPipeline.make(
            [AssistantContextAggregator(replies: replies), PlaybackReports(replies)],
            names: ["aggregator", "tail"]
        )
        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "Let me check."))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "q"]))
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        await sp.push(TTSStoppedFrame())
        _ = await waitUntil(3) { await store.messages.count == 1 }
        #expect(await store.messages == [ConversationMessage(role: .assistant, text: "Let me check.")])
    }
}
