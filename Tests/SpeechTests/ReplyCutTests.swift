import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import TestSupport

// The Stop button on a live conversation: the person cuts the reply, the conversation goes on.

@Suite("A reply cut by Stop")
struct ReplyCutTests {

    private static func states(_ frames: [any Frame]) -> [ConversationState] {
        frames.compactMap { ($0 as? StateFrame)?.state }
    }

    @Test("keeps the whole reply, marked where the person stopped hearing it")
    func cutCommitsHeardPrefix() async {
        let store = ConversationHistoryStore()
        let scripted = await ScriptedPipeline.replyHistory(store)

        await scripted.push(LLMResponseStartFrame())
        await scripted.push(LLMTextFrame(delta: "First part. Second part."))
        await scripted.push(SpokenTextFrame(text: "First part."))

        await scripted.pipeline.interrupt(reason: .replyCut)
        await scripted.settle()

        let messages = await store.messages
        #expect(messages.map(\.text) == ["First part. [not heard from here] Second part."])
        #expect(messages.first?.role == .assistant)
    }

    @Test("the UI goes back to listening, with no new turn, and the pipeline stays live")
    func cutReturnsToListening() async {
        let scripted = await ScriptedPipeline.make([TraceProcessor(), PassThroughProcessor()])

        await scripted.push(UserStoppedSpeakingFrame(reason: .silence))
        await scripted.push(TTSStartedFrame())
        #expect(Self.states(await scripted.frames(at: 1)).last == .speaking)

        await scripted.pipeline.interrupt(reason: .replyCut)
        await scripted.settle()

        let afterCut = await scripted.frames(at: 1)
        #expect(Self.states(afterCut).last == .listening)
        // The cut turn ends as abandoned; nothing starts a new one.
        #expect(afterCut.contains { frame in
            guard let outcome = (frame as? OutcomeFrame)?.outcome, case .abandoned = outcome else { return false }
            return true
        })
        #expect(Self.states(afterCut).filter { $0 == .thinking }.count == 1)

        // Still live: the next thing the person says opens a turn.
        await scripted.push(UserStartedSpeakingFrame())
        #expect(Self.states(await scripted.frames(at: 1)).last == .hearing(""))
    }
}
