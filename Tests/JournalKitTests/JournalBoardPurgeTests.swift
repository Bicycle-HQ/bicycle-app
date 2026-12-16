import Foundation
import Testing
import Base
@testable import JournalKit

// Deleting a board: a `boardDeleted` tombstone is committed first, then the rows are removed, so a crash between them still reads as deleted.
// Every test opens an in-memory database.

private let boardA = UUID(uuidString: "AAAAAAAA-0000-0000-0000-000000000001")!
private let boardB = UUID(uuidString: "BBBBBBBB-0000-0000-0000-000000000002")!
private let sessionA = "sess-a"
private let sessionB = "sess-b"

private func island(_ id: String, board: UUID, session: String) -> JournalEvent {
    JournalEvent(sessionID: session, boardID: board, kind: .canvasObjectCreated(
        CanvasEventPayload(objectID: id, objectJSON: #"{"id":"\#(id)"}"#, revision: 1, author: "model")))
}

private func turn(_ text: String, board: UUID, session: String) -> JournalEvent {
    JournalEvent(sessionID: session, boardID: board, kind: .turn(speaker: .user, text: text))
}

@Suite("Journal — deleting a board")
struct JournalBoardPurgeTests {

    private func seeded() throws -> Journal {
        let j = try Journal.inMemory()
        try j.append(turn("a's first word", board: boardA, session: sessionA))
        try j.append(island("island-a1", board: boardA, session: sessionA))
        try j.append(island("island-a2", board: boardA, session: sessionA))
        try j.append(turn("b's first word", board: boardB, session: sessionB))
        try j.append(island("island-b1", board: boardB, session: sessionB))
        return j
    }

    @Test("a tombstone alone makes replay skip the board, before any row is removed")
    func tombstoneIsHonouredByReplay() throws {
        // Tombstone committed, DELETE not run: the board's history must already read empty.
        let j = try seeded()
        try j.append(JournalEvent(sessionID: sessionA, boardID: boardA, kind: .boardDeleted))

        #expect(try j.events(boardID: boardA).isEmpty)
        #expect(try j.recentTurns(.board(id: boardA, sessionID: sessionA), count: 10).isEmpty)
        #expect(try j.allTurns(.board(id: boardA, sessionID: sessionA)).isEmpty)
        // The session view is folded from the same rows and must agree.
        #expect(try j.events(sessionID: sessionA).isEmpty)
        // The other board is untouched.
        #expect(try j.events(boardID: boardB).count == 2)
    }

    @Test("purge removes the board's rows and reports what went")
    func purgeRemovesRows() throws {
        let j = try seeded()
        let purged = try j.purge(boardID: boardA, sessionID: sessionA)

        #expect(purged.rows == 3, "one turn and two canvas objects")
        #expect(purged.canvasObjects == 2)
        #expect(try j.events(boardID: boardA).isEmpty)
        #expect(try j.events(sessionID: sessionA).isEmpty)
    }

    @Test("purge takes the tombstone with it, so a deleted board costs no disk at all")
    func purgeRemovesTheTombstoneToo() throws {
        let j = try seeded()
        try j.purge(boardID: boardA, sessionID: sessionA)
        #expect(try j.deletedBoardIDs().isEmpty,
                "the tombstone exists only for the window between itself and the DELETE")
    }

    @Test("another board's history survives, and references nothing that went")
    func otherBoardsAreUntouched() throws {
        // Islands are per board by construction; asserted here.
        let j = try seeded()
        try j.purge(boardID: boardA, sessionID: sessionA)

        let survivors = try j.events(boardID: boardB)
        #expect(survivors.count == 2)
        #expect(survivors.allSatisfy { $0.boardID == boardB })
        for event in survivors {
            guard case let .canvasObjectCreated(payload) = event.kind else { continue }
            #expect(!payload.objectJSON.contains(boardA.uuidString))
            #expect(!payload.objectID.contains(boardA.uuidString))
        }
        #expect(try j.recentTurns(.board(id: boardB, sessionID: sessionB), count: 10).count == 1)
    }

    @Test("purging a board that has no rows is a no-op that still leaves nothing behind")
    func purgingAnEmptyBoard() throws {
        let j = try seeded()
        let purged = try j.purge(boardID: UUID(), sessionID: "nobody")
        #expect(purged.rows == 0)
        #expect(purged.canvasObjects == 0)
        #expect(try j.deletedBoardIDs().isEmpty)
        #expect(try j.events(boardID: boardA).count == 3, "nothing else was touched")
    }

    @Test("an open dispatch and an open lookup on a deleted board stop being open")
    func openViewsSkipDeletedBoards() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: sessionA, boardID: boardA,
                                  kind: .dispatchSent(token: "tok", brief: "b", transcriptOffset: 0)))
        try j.append(JournalEvent(sessionID: sessionA, boardID: boardA,
                                  kind: .lookupStarted(runID: UUID(), brief: "q", cwd: "/repo",
                                                       parentSessionID: nil, verb: .claude)))
        #expect(try j.openDispatches().count == 1)
        #expect(try j.openLookups().count == 1)

        try j.append(JournalEvent(sessionID: sessionA, boardID: boardA, kind: .boardDeleted))
        #expect(try j.openDispatches().isEmpty)
        #expect(try j.openLookups().isEmpty)
    }

    @Test("the cards a session holds are purged by session, since cards are keyed that way")
    func purgeCardsBySession() throws {
        let j = try Journal.inMemory()
        let card = UUID()
        let at = Date(timeIntervalSince1970: 1_000_000)
        try j.append(JournalEvent(at: at, sessionID: sessionA, kind: .extractionStarted(
            cardID: card, repoPath: "/repo", sessionName: "s", briefExcerpt: "b",
            window: TurnWindow(transcriptPath: "/t", startOffset: 0, endOffset: 1,
                               rootUUID: "r", promptID: "p"),
            dispatchedAt: at, stoppedAt: at)))
        try j.append(JournalEvent(sessionID: sessionB, kind: .extractionStarted(
            cardID: UUID(), repoPath: "/repo", sessionName: "s", briefExcerpt: "b",
            window: TurnWindow(transcriptPath: "/t", startOffset: 0, endOffset: 1,
                               rootUUID: "r", promptID: "p"),
            dispatchedAt: at, stoppedAt: at)))

        #expect(try JournalOutcomeStore(journal: j).purge(sessionID: sessionA) == 1)
        #expect(try j.cards(sessionID: sessionA).isEmpty)
        #expect(try j.cards(sessionID: sessionB).count == 1, "another session keeps its cards")
    }
}
