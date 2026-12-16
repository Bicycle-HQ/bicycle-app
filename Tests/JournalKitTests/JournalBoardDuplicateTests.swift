import Foundation
import Testing
import Base
import KnowledgeBase
import Work
import GRDB
@testable import JournalKit

// Duplicate Board: emptying either board must leave the other as it was.

private let original = UUID(uuidString: "AAAAAAAA-0000-0000-0000-0000000000D1")!
private let copy = UUID(uuidString: "BBBBBBBB-0000-0000-0000-0000000000D2")!
private let originalSession = "sess-original"
private let copySession = "sess-copy"

private func seeded() throws -> Journal {
    let j = try Journal.inMemory()
    try j.append(JournalEvent(sessionID: originalSession, boardID: original,
                              kind: .turn(speaker: .user, text: "how does the ring buffer drain")))
    try j.append(JournalEvent(sessionID: originalSession, boardID: original, kind: .canvasObjectCreated(
        CanvasEventPayload(objectID: "island-1", objectJSON: #"{"id":"island-1"}"#, revision: 1, author: "model"))))
    let source = BoardRetrievalSource(boardID: original, sourceID: "doc:ring", kind: .doc,
                                      provenance: "/repo/ring.md", title: "Ring buffer",
                                      text: "The ring buffer drains on the audio thread.")
    try j.upsertBoardSource(source, chunks: ["The ring buffer drains on the audio thread."])
    let now = Date(timeIntervalSince1970: 1_000_000)
    try j.upsertBoardDocument(BoardDocument(boardID: original, docID: "project-overview", kind: .overview,
                                            title: "Overview", markdown: "# Overview", jobID: nil,
                                            createdAt: now, updatedAt: now))
    return j
}

private func card(session: String, board: UUID?) -> JournalEvent {
    let at = Date(timeIntervalSince1970: 1_000_000)
    return JournalEvent(at: at, sessionID: session, boardID: board, kind: .extractionStarted(
        cardID: UUID(), repoPath: "/repo", sessionName: "s", briefExcerpt: "b",
        window: TurnWindow(transcriptPath: "/t", startOffset: 0, endOffset: 1, rootUUID: "r", promptID: "p"),
        dispatchedAt: at, stoppedAt: at))
}

/// A board with one finished look-up and every row that names it.
private let runID = UUID(uuidString: "CCCCCCCC-0000-0000-0000-0000000000D3")!
private let parentSession = "11111111-2222-3333-4444-555555555555"

private func seededWithIDs() throws -> Journal {
    let j = try seeded()
    let scope = ConversationScope.board(id: original, sessionID: originalSession)
    let turnID = try j.append(JournalEvent(sessionID: originalSession, boardID: original,
                                           kind: .turn(speaker: .canvas, text: "here is the answer"))).id!
    try j.recordSummary(scope, summary: ConversationSummary(text: "so far", coversThroughEventID: turnID))
    try j.recordStarted(scope, runID: runID, brief: "where does it drain", cwd: "/repo",
                        parentSessionID: parentSession, verb: .claude)
    try j.append(JournalEvent(sessionID: originalSession, boardID: original,
                              kind: .lookupAnswered(runID: runID, spoken: "on the audio thread", detail: "d",
                                                    costUSD: nil)))
    try j.append(card(session: originalSession, board: original))
    try j.append(JournalEvent(sessionID: originalSession, boardID: original,
                              kind: .dispatchSent(token: UUID().uuidString.lowercased(), brief: "b",
                                                  transcriptOffset: 0)))
    let island = "working-\(runID.uuidString.lowercased())"
    try j.append(JournalEvent(sessionID: originalSession, boardID: original, kind: .canvasObjectCreated(
        CanvasEventPayload(objectID: island, objectJSON: #"{"id":"\#(island)"}"#, revision: 1, author: "model"))))
    let at = Date(timeIntervalSince1970: 1_000_000)
    try j.record([
        ActivityAppend(boardID: original, sessionID: originalSession, runID: runID, islandID: island, at: at,
                       fact: .runStarted(brief: "where does it drain", verb: "claude", cwd: "/repo",
                                         parentIslandID: nil, parentRule: "")),
        ActivityAppend(boardID: original, sessionID: originalSession, runID: runID, islandID: island,
                       at: at.addingTimeInterval(1), fact: .runEnded(rule: "answered", text: "on the audio thread")),
    ])
    try j.storeBoardMemories([BoardMemory(source: "/repo/ring.swift", title: "Drain", text: "drains on audio")],
                             boardID: original, runID: runID)
    try j.upsertBoardDocument(BoardDocument(boardID: original, docID: runID.uuidString.lowercased(), kind: .record,
                                            title: "Record", markdown: "## Job \(runID.uuidString.lowercased())",
                                            jobID: runID.uuidString.lowercased(), createdAt: at, updatedAt: at))
    return j
}

/// Every id of each kind a board's rows hold, columns and payloads both.
private func ids(_ j: Journal, board: UUID) throws -> [String: Set<String>] {
    var out: [String: Set<String>] = [:]
    func add(_ kind: String, _ id: String?) { if let id { out[kind, default: []].insert(id.lowercased()) } }
    for event in try j.events(boardID: board) {
        switch event.kind {
        case let .dispatchSent(token, _, _), let .dispatchAbandoned(token, _): add("token", token)
        case let .lookupStarted(run, _, _, _, _), let .lookupAnswered(run, _, _, _, _, _, _):
            add("run", run.uuidString)
        case let .canvasObjectCreated(payload):
            add("object", payload.objectID)
            let json = try JSONSerialization.jsonObject(with: Data(payload.objectJSON.utf8)) as? [String: Any]
            add("object", json?["id"] as? String)
        default: break
        }
        add("card", event.kind.cardID?.uuidString)
        add("row", event.id.map(String.init))
    }
    let key = board.uuidString
    try j.queue.read { db in
        for row in try Row.fetchAll(db, sql: "SELECT runID, islandID FROM activity WHERE boardID = ?", arguments: [key]) {
            add("run", row["runID"]); add("object", row["islandID"])
        }
        for run in try String.fetchAll(db, sql: "SELECT runID FROM board_memories WHERE boardID = ?", arguments: [key]) {
            add("run", run)
        }
        for row in try Row.fetchAll(db, sql: "SELECT docID, jobID FROM board_documents WHERE boardID = ? AND kind = 'record'",
                                    arguments: [key]) {
            add("document", row["docID"]); add("run", row["jobID"])
        }
    }
    return out
}

@Suite("Journal — duplicating a board")
struct JournalBoardDuplicateTests {

    @Test("clearing either board with its memory leaves the other's history, index and documents")
    func clearingOneLeavesTheOther() throws {
        for (cleared, kept) in [(original, copy), (copy, original)] {
            let j = try seeded()
            try j.duplicate(boardID: original, sessionID: originalSession, to: copy, sessionID: copySession)
            try j.clear(boardID: cleared, memory: true)

            #expect(try j.events(boardID: cleared).isEmpty)
            #expect(try j.events(boardID: kept).count == 2, "the turn and the island")
            #expect(try j.lexicalBoardChunkIDs(boardID: kept, query: "ring buffer", limit: 5).count == 1,
                    "the kept board's chunk is still in its keyword index")
            #expect(try j.lexicalBoardChunkIDs(boardID: cleared, query: "ring buffer", limit: 5).isEmpty)
            #expect(try j.boardDocuments(boardID: kept, kind: nil).map(\.docID) == ["project-overview"])
            #expect(try j.boardDocuments(boardID: cleared, kind: nil).isEmpty)
        }
    }

    @Test("the copy's rows carry the copy's session id")
    func copyTakesTheNewSession() throws {
        let j = try seeded()
        try j.duplicate(boardID: original, sessionID: originalSession, to: copy, sessionID: copySession)

        #expect(try j.events(sessionID: copySession).count == 2)
        #expect(try j.events(boardID: copy).allSatisfy { $0.sessionID == copySession })
        #expect(try j.events(sessionID: originalSession).count == 2, "the original is not moved")
    }

    @Test("purging the original session's cards leaves the copy's cards")
    func cardsAreKeptPerSession() throws {
        let j = try seeded()
        try j.append(card(session: originalSession, board: original))
        // A legacy card carries no board, only the session.
        try j.append(card(session: originalSession, board: nil))
        try j.duplicate(boardID: original, sessionID: originalSession, to: copy, sessionID: copySession)

        #expect(try j.cards(sessionID: copySession).count == 2)
        try j.purgeCards(sessionID: originalSession)
        #expect(try j.cards(sessionID: originalSession).isEmpty)
        #expect(try j.cards(sessionID: copySession).count == 2)
    }

    @Test("no id the copy owns is shared with the original, and what points at an id follows it")
    func everyIDIsNew() throws {
        let j = try seededWithIDs()
        try j.duplicate(boardID: original, sessionID: originalSession, to: copy, sessionID: copySession)

        let before = try ids(j, board: original)
        let after = try ids(j, board: copy)
        for kind in ["token", "run", "object", "card", "row", "document"] {
            #expect(before[kind]?.isEmpty == false, "the seed holds a \(kind) id")
            #expect(before[kind, default: []].isDisjoint(with: after[kind, default: []]), "\(kind) ids are shared")
            #expect(before[kind]?.count == after[kind]?.count, "every \(kind) id was copied")
        }
        // The new run id is the one every row of the copy names.
        #expect(after["run"]?.count == 1)
        // The summary points at the copy's own turn row.
        let summary = try #require(try j.latestSummary(.board(id: copy, sessionID: copySession)))
        let turn = try j.events(boardID: copy).last { if case .turn(.canvas, _, _) = $0.kind { true } else { false } }
        #expect(summary.coversThroughEventID == turn?.id)
        // The look-up still names the session it forked from: that is not Canvas's.
        let started = try j.events(boardID: copy).compactMap { event -> String? in
            if case let .lookupStarted(_, _, _, parent, _) = event.kind { parent } else { nil }
        }
        #expect(started == [parentSession])
    }

    @Test("after a restore, both boards' look-up runs are listed")
    @MainActor
    func bothBoardsRestoreTheirRuns() throws {
        let j = try seededWithIDs()
        try j.duplicate(boardID: original, sessionID: originalSession, to: copy, sessionID: copySession)

        let lookups = LookupCoordinator()
        lookups.restore(try j.runs(boardID: original))
        lookups.restore(try j.runs(boardID: copy))
        #expect(lookups.runs.filter { $0.scope.boardID == original }.count == 1)
        #expect(lookups.runs.filter { $0.scope.boardID == copy }.count == 1)
    }
}
