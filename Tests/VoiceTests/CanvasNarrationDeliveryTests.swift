import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage

/// The whole path a drawing takes to the model's ears.
final class ManualNarrationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date: Date
    init(_ date: Date = Date(timeIntervalSince1970: 1_000)) { self.date = date }
    var now: @Sendable () -> Date { { [self] in lock.lock(); defer { lock.unlock() }; return date } }
    func advance(_ interval: TimeInterval) { lock.lock(); date += interval; lock.unlock() }
}

@Suite("Canvas narration reaches the request")
struct CanvasNarrationDeliveryTests {

    private static func factStore() throws -> FactStore {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document())
        return store
    }

    /// Hops 2 → 5 → 6, end to end, with no pipeline in between: append to the registry the way
    /// `BoardCanvasScreen`'s narration sink does, read it back the way `VoiceModel`'s `recentUserDrawing`
    /// closure does, assemble, build the Anthropic request `claude-haiku-4-5` was reached over — and read the
    /// sentence back out of the system blocks that actually go on the wire.
    @Test("a narration sentence appended for a board lands in the Anthropic request's live system block")
    func narrationReachesTheAnthropicSystemBlocks() throws {
        let registry = CanvasCoordinatorRegistry()
        let boardID = UUID()
        registry.appendNarration("user connected Fact Store to Vector DB", for: boardID)

        // Exactly `VoiceModel`'s closure, with a `.board` scope's id.
        let recentUserDrawing: () -> [String]? = { registry.narration(for: boardID) }

        let assembled = try VoiceContext(store: Self.factStore()).assemble(
            sessionID: "s1", canvas: "nodes: vector-db \"Vector DB\"",
            recentUserDrawing: recentUserDrawing()
        )
        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .claudeOAuth, token: "sk-ant-oat"),
            context: assembled, utterance: "i added a vector db, what do you think?"
        )
        let body = try VoiceRequestTests.body(request)
        let system = try #require(body["system"] as? [[String: Any]])
        let texts = system.compactMap { $0["text"] as? String }
        #expect(texts.contains { $0.contains("user connected Fact Store to Vector DB") },
                "the sentence must be on the wire, not merely in the registry")
        // And below the cache boundary: the block carrying it must not be the one marked `ephemeral`, or
        // every drawing would invalidate the prefix.
        let carrier = try #require(system.first { ($0["text"] as? String)?.contains("Vector DB") == true })
        #expect(carrier["cache_control"] == nil)
    }

    /// Hop 4, the one that actually broke.
    @Test("a fresh sentence survives an unrelated turn committing")
    func freshNarrationSurvivesACommit() {
        let registry = CanvasCoordinatorRegistry()
        let boardID = UUID()
        registry.appendNarration("user connected Fact Store to Vector DB", for: boardID)

        // The greeting turn commits.
        registry.expireNarration(for: boardID)

        #expect(registry.narration(for: boardID) == ["user connected Fact Store to Vector DB"],
                "a sentence the person has not had a chance to ask about yet must outlive one commit")
    }

    /// The other half of the same rule: the ring is still not a transcript.
    @Test("a stale sentence is expired on the next commit")
    func staleNarrationExpiresOnCommit() {
        let clock = ManualNarrationClock()
        let registry = CanvasCoordinatorRegistry(now: clock.now)
        let boardID = UUID()
        registry.appendNarration("user moved the Vector DB node", for: boardID)

        clock.advance(CanvasCoordinatorRegistry.narrationRetention + 1)
        registry.expireNarration(for: boardID)

        #expect(registry.narration(for: boardID).isEmpty)
    }

    @Test("expiry keeps the fresh sentences and drops only the stale ones, oldest first")
    func expiryIsPerSentence() {
        let clock = ManualNarrationClock()
        let registry = CanvasCoordinatorRegistry(now: clock.now)
        let boardID = UUID()
        registry.appendNarration("user relabeled Vector to Vector DB", for: boardID)
        clock.advance(CanvasCoordinatorRegistry.narrationRetention + 1)
        registry.appendNarration("user connected Fact Store to Vector DB", for: boardID)

        registry.expireNarration(for: boardID)

        #expect(registry.narration(for: boardID) == ["user connected Fact Store to Vector DB"])
    }
}
