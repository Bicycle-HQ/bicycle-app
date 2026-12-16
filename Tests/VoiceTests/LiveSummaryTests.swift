import Foundation
import Testing
@testable import Base
@testable import Compose

/// A regenerated summary reaches the LIVE prompt, and the turns it covers stop being sent with every request.
struct LiveSummaryTests {

    private static func store(sink: @escaping @Sendable (ConversationMessage.Role, String) -> Void = { _, _ in })
        -> ConversationHistoryStore {
        ConversationHistoryStore(ConversationHistory(), sink: { role, text in sink(role, text) })
    }

    @Test("the history handed to the request drops covered turns and keeps the ones after them")
    func coveredTurnsAreNotSent() async {
        let history = Self.store()
        _ = await history.appendUser("one")
        _ = await history.appendAssistant("two")
        await history.markCovered(through: 2)

        let after = await history.appendUser("three")
        #expect(after.map(\.text) == ["three"], "what the request carries")
        #expect(await history.messages.map(\.text) == ["one", "two", "three"], "what the store still holds")
        #expect(await history.messagesForRequest.map(\.text) == ["three"])
    }

    @Test("every turn still reaches the ledger, covered or not")
    func theLedgerKeepsEverything() async {
        let written = Recorder()
        let history = Self.store(sink: { _, text in written.append(text) })
        _ = await history.appendUser("one")
        await history.markCovered(through: 1)
        _ = await history.appendAssistant("two")
        #expect(written.items == ["one", "two"])
    }

    @Test("coverage never runs past what is there and never goes backwards")
    func coverageIsClamped() async {
        let history = Self.store()
        _ = await history.appendUser("one")
        await history.markCovered(through: 9)
        #expect(await history.messagesForRequest.isEmpty)
        await history.markCovered(through: 0)
        #expect(await history.messagesForRequest.isEmpty, "a later, smaller coverage does not un-cover")
    }

    @Test("a landed regeneration carries its text into the live prompt and covers the turns it read")
    func landingUpdatesTheLivePromptAndCoverage() async {
        let history = Self.store()
        _ = await history.appendUser("one")
        _ = await history.appendAssistant("two")

        let live = LiveSummary(history: history)
        await live.regenerationStarted()
        // A turn recorded while the summariser was running is NOT covered by the summary it produces, and
        // must still be sent.
        _ = await history.appendUser("three")

        await live.landed(.recorded(ConversationSummary(text: "They talked about speech.", coversThroughEventID: 7)))
        #expect(await live.text == "They talked about speech.")
        #expect(await history.messagesForRequest.map(\.text) == ["three"])
    }

    @Test("a regeneration that failed or was skipped changes neither the summary nor the coverage")
    func aFailedRegenerationChangesNothing() async {
        let history = Self.store()
        _ = await history.appendUser("one")
        let live = LiveSummary(history: history, text: "the summary it started with")
        await live.regenerationStarted()

        await live.landed(.failed("no model"))
        #expect(await live.text == "the summary it started with")
        #expect(await history.messagesForRequest.count == 1)

        await live.landed(.skipped(turnCount: 0))
        #expect(await history.messagesForRequest.count == 1)
    }
}

private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [String] = []
    var items: [String] { lock.lock(); defer { lock.unlock() }; return _items }
    func append(_ item: String) { lock.lock(); _items.append(item); lock.unlock() }
}
