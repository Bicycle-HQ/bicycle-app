import Foundation
import Base
import AssemblyCore

/// The shared engine's boards on the Mac: the person's real boards, read and written through `MacBoardSyncHost`.
/// Objects reach the board live through `BoardCommandApplier`, so they are not written here; turns have this one writer.
@MainActor
public final class MacBoardStorage: BoardStorage {
    private let host: MacBoardSyncHost
    private let rename: @MainActor (UUID, String, _ auto: Bool) -> Void
    private let remove: @MainActor (UUID) -> Void
    /// Highest engine `seq` already in the Mac journal, per board.
    private var written: [UUID: Int64] = [:]
    /// Last text in the Mac journal per spoken turn id, per board: a changed text is appended again and folds on read.
    private var spoken: [UUID: [UUID: String]] = [:]
    /// After each appended turn; the `Bool` is whether it is Bicycle's reply.
    public var onAppended: (@MainActor (ConversationScope, Bool) -> Void)?

    public init(host: MacBoardSyncHost, rename: @escaping @MainActor (UUID, String, Bool) -> Void,
                remove: @escaping @MainActor (UUID) -> Void) {
        self.host = host
        self.rename = rename
        self.remove = remove
    }

    public func readIndex() async throws -> [BoardIndexEntry] {
        var entries: [BoardIndexEntry] = []
        for id in host.listedBoardIDs() {
            guard let board = await host.exportBoard(id) else { continue }
            var entry = BoardIndexEntry(board.snapshot)
            entry.folder = host.folder(id)
            entries.append(entry)
        }
        return entries
    }

    /// The Mac's board list owns the order.
    public func writeIndex(_ entries: [BoardIndexEntry]) async throws {}

    public func readSnapshot(_ id: UUID) async throws -> BoardSnapshot? {
        await host.exportBoard(id)?.snapshot
    }

    /// A new board is adopted; a known one takes only its title.
    public func writeSnapshot(_ snapshot: BoardSnapshot) async throws {
        guard let current = await host.exportBoard(snapshot.boardID)?.snapshot else {
            _ = await host.adoptBoard(HostBoard(snapshot: snapshot, ledger: []))
            return
        }
        let title = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != current.title else { return }
        rename(snapshot.boardID, title, !snapshot.titledByPerson)
    }

    /// The engine numbers its rows after the highest id read here, so `seq` above it is new.
    public func readLedger(_ id: UUID) async throws -> [JournalEvent] {
        let ledger = await host.exportBoard(id)?.ledger ?? []
        written[id] = max(written[id] ?? 0, ledger.compactMap(\.id).max() ?? 0)
        remember(ledger, boardID: id)
        return ledger
    }

    public func writeLedger(_ events: [JournalEvent], boardID: UUID) async throws {
        let last = written[boardID] ?? 0
        let fresh = events.filter { event in
            if (event.id ?? 0) > last { return true }
            guard case let .spokenUserTurn(id, text) = event.kind, let held = spoken[boardID]?[id] else { return false }
            return held != text
        }
        guard !fresh.isEmpty, let board = try host.appendTurns(fresh, boardID: boardID) else { return }
        written[boardID] = max(last, fresh.compactMap(\.id).max() ?? 0)
        remember(fresh, boardID: boardID)
        let scope = ConversationScope.board(id: boardID, sessionID: board.sessionID)
        for event in MacBoardSnapshot.ledger(fresh) {
            if case let .turn(speaker, _, _) = event.kind { onAppended?(scope, speaker == .canvas) } else { onAppended?(scope, false) }
        }
    }

    private func remember(_ events: [JournalEvent], boardID: UUID) {
        for event in events {
            if case let .spokenUserTurn(id, text) = event.kind { spoken[boardID, default: [:]][id] = text }
        }
    }

    public func delete(_ id: UUID) async throws {
        remove(id)
    }
}
