import Foundation
import Testing
@testable import Base
@testable import Compose

@Suite("ConversationHistoryStore — the durable sink")
struct ConversationHistorySinkTests {

    @Test("every append reaches the sink, in order, with its role")
    func appendsReachSink() async {
        final class Box: @unchecked Sendable { var seen: [(ConversationMessage.Role, String)] = [] }
        let box = Box()
        let store = ConversationHistoryStore(sink: { box.seen.append(($0, $1)) })
        await store.appendUser("hi")
        await store.appendAssistant("hello")
        #expect(box.seen.map(\.1) == ["hi", "hello"])
        #expect(box.seen.map(\.0) == [.user, .assistant])
    }

    @Test("a seeded store starts with the seed AND keeps appending after it")
    func seededStore() async {
        let seed = ConversationHistory(messages: [ConversationMessage(role: .user, text: "yesterday")])
        let store = ConversationHistoryStore(seed)
        await store.appendAssistant("today")
        #expect(await store.messages.map(\.text) == ["yesterday", "today"])
    }

    @Test("a failing sink is reported, and the in-memory append still happens")
    func failingSinkDoesNotDropTurn() async {
        struct Boom: Error {}
        final class Box: @unchecked Sendable { var errors: [String] = [] }
        let box = Box()
        let store = ConversationHistoryStore(sink: { _, _ in throw Boom() })
        await store.setOnSinkError { box.errors.append($0) }
        await store.appendUser("still here")
        #expect(await store.messages.map(\.text) == ["still here"])
        #expect(box.errors.count == 1)
    }

    @Test("an agent's answer joins history as a context note, and reaches the agent sink as .agent")
    func agentAnswerIsAssistantInMemoryAndAgentOnDisk() async {
        // VOI-71: a lookup's answer must be in the NEXT request's history
        // (the model follows up from it) and in the ledger as the agent's
        // turn, not Canvas's — two consumers, one append. In memory it is a
        // context note (2026-09-23): the model must not read it as its own.
        final class Box: @unchecked Sendable { var sink: [String] = []; var agent: [String] = [] }
        let box = Box()
        let store = ConversationHistoryStore(sink: { _, text in box.sink.append(text) },
                                             agentSink: { box.agent.append($0) })
        await store.appendAgent("Four callers, all in CanvasCore.")
        #expect(await store.messages == [ConversationMessage(role: .context, text: "Four callers, all in CanvasCore.")])
        #expect(box.agent == ["Four callers, all in CanvasCore."])
        #expect(box.sink.isEmpty, "not written twice — the agent sink is the durable path for an agent turn")
    }

    @Test("no sink: exactly the old behaviour")
    func noSink() async {
        let store = ConversationHistoryStore()
        await store.appendUser("x")
        #expect(await store.messages.count == 1)
    }
}
