import Foundation
import Testing
@testable import Base
@testable import Stage

// Wave 6 (VOI-232), Review Focus 5: board events are per board. With two
// boards open, a cue shown on board B moves B's walk cursor and leaves board
// A's where it was. Both boards hold an island with the same id and the same
// walk, so a cue that reached A's walk store would move A's cursor.

/// What the app does with a shown island cue (`AppModel.boardEvent`): hands
/// it to that board's walk store.
@MainActor
private final class WalkCueObserver: BoardEventObserver {
    let walks: WalkRegistry
    init(walks: WalkRegistry) { self.walks = walks }
    func boardEvent(_ event: BoardEvent, board boardID: UUID) {
        if case let .islandCueShown(address) = event {
            walks.store(for: boardID).send(.cue(address, for: .localPerson))
        }
    }
}

private final class StillClock: DeltaCoalescerClock, Sendable {
    func now() async -> TimeInterval { 0 }
    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {}
}

@Suite("Board events, two boards (VOI-232)")
@MainActor
struct BoardEventsTwoBoardsTests {
    static let island = "island-1"
    static let root = Address(surface: island)
    static let steps = ["p1", "p2", "p3"].map { Address(surface: island, part: $0) }

    private func coordinator(_ boardID: UUID) -> BoardCanvasCoordinator {
        let c = BoardCanvasCoordinator(boardID: boardID, sessionID: "sess-\(boardID.uuidString.prefix(4))",
                                       events: [], appendEvent: { _ in }, narrationSink: { _ in },
                                       sendToPage: { _, _ in }, clock: StillClock())
        c.mintIsland(id: Self.island, type: "openui", title: Self.island,
                     document: IslandDocument(text: "root = Card([])", source: .authored(jobID: UUID(), model: "m")),
                     parentIslandID: nil)
        return c
    }

    @Test("a cue shown on board B leaves board A's walk cursor unchanged")
    func cueOnBLeavesAsWalkCursor() async throws {
        let (a, b) = (UUID(), UUID())
        let registry = CanvasCoordinatorRegistry()
        let (coordinatorA, coordinatorB) = (coordinator(a), coordinator(b))
        registry.register(coordinatorA, for: a)
        registry.register(coordinatorB, for: b)
        let walks = WalkRegistry()
        let observer = WalkCueObserver(walks: walks)
        registry.addObserver(observer, board: a)
        registry.addObserver(observer, board: b)
        let (storeA, storeB) = (walks.store(for: a), walks.store(for: b))
        await storeA.push(Walk(root: Self.root, steps: Self.steps, cursor: 0), for: .localPerson)
        await storeB.push(Walk(root: Self.root, steps: Self.steps, cursor: 0), for: .localPerson)

        #expect(coordinatorB.showCue(Self.steps[2]))
        await storeB.drain()
        await storeA.drain()

        let walkB = try #require(await storeB.walk(root: Self.root, for: .localPerson))
        let walkA = try #require(await storeA.walk(root: Self.root, for: .localPerson))
        #expect(walkB.cursor == 2, "board B's cue did not reach board B's walk")
        #expect(walkA.cursor == 0, "board B's cue moved board A's walk cursor")
    }
}
