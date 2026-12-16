import Foundation
import Base
import Stage
import Work
import AssemblyCore

/// Bicycle Cloud board sync, behind the hidden `syncBoardsToCloud` setting. Stores are seams so tests run in memory.
@MainActor
public final class MacBoardSyncHost: BoardSyncHost {
    public struct Seams {
        public var boards: @MainActor () -> [Board]
        public var events: @MainActor (UUID) -> [JournalEvent]
        /// `nil` when the board is not open; then folded from `events`.
        public var openObjects: @MainActor (UUID) -> [CanvasObject]?
        public var append: @MainActor (JournalEvent) throws -> Int64?
        public var adopt: @MainActor (Board) -> Bool
        public var fallbackName: @MainActor () -> String
        public var now: @Sendable () -> Date

        public init(boards: @escaping @MainActor () -> [Board],
                    events: @escaping @MainActor (UUID) -> [JournalEvent],
                    openObjects: @escaping @MainActor (UUID) -> [CanvasObject]?,
                    append: @escaping @MainActor (JournalEvent) throws -> Int64?,
                    adopt: @escaping @MainActor (Board) -> Bool,
                    fallbackName: @escaping @MainActor () -> String,
                    now: @escaping @Sendable () -> Date = { Date() }) {
            self.boards = boards
            self.events = events
            self.openObjects = openObjects
            self.append = append
            self.adopt = adopt
            self.fallbackName = fallbackName
            self.now = now
        }
    }

    private let seams: Seams

    public init(_ seams: Seams) {
        self.seams = seams
    }

    public func syncedBoardIDs() -> Set<UUID> {
        Set(seams.boards().map(\.id))
    }

    /// The boards the Mac rail lists: archived ones stay off the list.
    func listedBoardIDs() -> [UUID] {
        seams.boards().filter { !$0.isArchived }.map(\.id)
    }

    /// The board's sidebar folder, as the Mac rail groups it; nil for none.
    func folder(_ id: UUID) -> String? {
        guard let cwd = seams.boards().first(where: { $0.id == id })?.cwd.trimmingCharacters(in: .whitespaces),
              !cwd.isEmpty else { return nil }
        return BoardFolders.sidebarFolder(cwd)
    }

    public func exportBoard(_ id: UUID) async -> HostBoard? {
        guard let board = seams.boards().first(where: { $0.id == id }) else { return nil }
        let events = seams.events(id)
        let objects = seams.openObjects(id) ?? Array(CanvasReplay.state(from: events).objects.values)
        return HostBoard(snapshot: MacBoardSnapshot.snapshot(of: board, objects: objects, updatedAt: board.lastActivity),
                         ledger: MacBoardSnapshot.ledger(events))
    }

    /// Turn rows re-scoped to the board's session and appended; `nil` when the Mac has no such board.
    func appendTurns(_ events: [JournalEvent], boardID: UUID) throws -> Board? {
        guard let board = seams.boards().first(where: { $0.id == boardID }) else { return nil }
        for event in MacBoardSnapshot.ledger(events) {
            _ = try seams.append(JournalEvent(at: event.at, sessionID: board.sessionID, boardID: boardID, kind: event.kind))
        }
        return board
    }

    public func adoptBoard(_ incoming: HostBoard) async -> Int64? {
        guard !syncedBoardIDs().contains(incoming.snapshot.boardID) else { return nil }
        let board = MacBoardSnapshot.board(from: incoming.snapshot, ledger: incoming.ledger,
                                           fallbackName: seams.fallbackName(), now: seams.now())
        var lastTurn: Int64 = 0
        do {
            for event in MacBoardSnapshot.journal(for: board, snapshot: incoming.snapshot, ledger: incoming.ledger) {
                let id = try seams.append(event)
                switch event.kind {
                case .turn, .spokenUserTurn: lastTurn = max(lastTurn, id ?? 0)
                default: break
                }
            }
        } catch {
            Trace.line("board-sync: journal write for \(board.id.uuidString.prefix(8)) failed: \(error)")
            return nil
        }
        guard seams.adopt(board) else { return nil }
        return lastTurn
    }
}
