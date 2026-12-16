import Foundation
import Base

// Mac board <-> web `BoardSnapshot`. Folder, harness, keywords and archive stay on the Mac; only turn rows go on the cloud ledger.

public struct HostBoard: Sendable, Equatable {
    public var snapshot: BoardSnapshot
    public var ledger: [JournalEvent]

    public init(snapshot: BoardSnapshot, ledger: [JournalEvent]) {
        self.snapshot = snapshot
        self.ledger = ledger
    }
}

public enum MacBoardSnapshot {
    /// Objects sorted by id, as the web's save sorts them.
    public static func snapshot(of board: Board, objects: [CanvasObject], updatedAt: Date) -> BoardSnapshot {
        BoardSnapshot(boardID: board.id, title: board.name, titledByPerson: !board.autoNamed,
                      updatedAt: BoardTime.string(updatedAt), objects: objects.sorted { $0.id < $1.id })
    }

    public static func ledger(_ events: [JournalEvent]) -> [JournalEvent] {
        events.filter { event in
            switch event.kind {
            case .turn, .spokenUserTurn: true
            default: false
            }
        }
    }

    /// `fallbackName` is used when the snapshot has no title; it stays `autoNamed`.
    public static func board(from snapshot: BoardSnapshot, ledger: [JournalEvent], fallbackName: String,
                             agent: Board.Agent = .claude, now: Date = Date()) -> Board {
        let title = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let updated = BoardTime.date(snapshot.updatedAt)
        let created = ledger.map(\.at).min() ?? updated ?? now
        var board = Board(id: snapshot.boardID, name: title.isEmpty ? fallbackName : title, cwd: "",
                          target: .headless(agent: agent, sessionID: UUID()), createdAt: created,
                          autoNamed: title.isEmpty || !snapshot.titledByPerson)
        board.updatedAt = updated.map { max($0, created) }
        return board
    }

    /// Turns re-scoped to the board's session, unnumbered, then one `canvasObjectCreated` per object.
    public static func journal(for board: Board, snapshot: BoardSnapshot, ledger: [JournalEvent]) -> [JournalEvent] {
        let turns = Self.ledger(ledger).map { event in
            JournalEvent(at: event.at, sessionID: board.sessionID, boardID: board.id, kind: event.kind)
        }
        let at = board.lastActivity
        let canvas = snapshot.journal(sessionID: board.sessionID).map { event in
            JournalEvent(at: at, sessionID: event.sessionID, boardID: board.id, kind: event.kind)
        }
        return turns + canvas
    }
}
