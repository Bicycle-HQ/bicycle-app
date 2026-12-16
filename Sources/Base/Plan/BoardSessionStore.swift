import Foundation
import Synchronization

/// A skill session the board keeps, one per board: the agent run, the brainstorm, the decision.
public protocol SavedBoardSession: Codable, Equatable, Sendable {
    /// Names the session's saved row.
    static var pack: String { get }
    var id: UUID { get }
    var paused: Bool { get set }
    /// Live and idle past its limit, so it parks.
    func idles(at now: Date) -> Bool
}

/// Where the board's sessions are saved, so they outlive a quit. `json` nil: the session was closed.
public protocol BoardSessionLedger: Sendable {
    func recordBoardSession(pack: String, board: UUID, json: String?) throws
    /// The board's last saved session of `pack`; nil when it was closed or never opened.
    func boardSession(pack: String, board: UUID) throws -> String?
}

/// The board's skill sessions, by board. With a ledger attached every change is saved and read back when the board opens.
public class BoardSessionStore<Session: SavedBoardSession>: @unchecked Sendable {
    private let sessions = Mutex<[UUID: Session]>([:])
    private let ledger = Mutex<(any BoardSessionLedger)?>(nil)
    /// Serial, so the last change is the last row.
    private let saving = SerialWriter(label: "board-session.save." + Session.pack)
    private let saves = Mutex(Saves())
    private let pauseHandler = Mutex<(@Sendable (UUID) -> Void)?>(nil)

    /// Boards with a save queued, and what each last saved, so a burst of changes writes one row.
    private struct Saves {
        var queued: Set<UUID> = []
        var saved: [UUID: Session?] = [:]
        var restored: Set<UUID> = []
    }

    public init() {}

    /// Called once, when the journal opens.
    public func attach(_ ledger: any BoardSessionLedger) {
        self.ledger.withLock { $0 = ledger }
    }

    public func session(board: UUID) -> Session? {
        sessions.withLock { $0[board] }
    }

    public func first(where matches: (Session) -> Bool) -> Session? {
        sessions.withLock { $0.values.first(where: matches) }
    }

    /// Replaces the board's previous session.
    public func put(_ session: Session, board: UUID) {
        sessions.withLock { $0[board] = session }
        save(board: board)
    }

    /// `only` keeps a change from landing on a newer session of the same board.
    @discardableResult
    public func update(board: UUID, only id: UUID? = nil, _ change: (inout Session) -> Void) -> Session? {
        let updated = sessions.withLock { all -> Session? in
            guard var session = all[board], id == nil || session.id == id else { return nil }
            change(&session)
            all[board] = session
            return session
        }
        if updated != nil { save(board: board) }
        return updated
    }

    public func close(board: UUID) {
        sessions.withLock { $0[board] = nil }
        save(board: board)
    }

    /// Called when a session is parked for idling, so the app can rewrite its island.
    public func setPauseHandler(_ handler: @escaping @Sendable (UUID) -> Void) {
        pauseHandler.withLock { $0 = handler }
    }

    /// Parks a live session first when it idled past its limit.
    public func sessionParkingIfIdle(board: UUID, now: Date = Date()) -> Session? {
        let (session, parkedNow) = sessions.withLock { all -> (Session?, Bool) in
            guard var session = all[board] else { return (nil, false) }
            guard session.idles(at: now) else { return (session, false) }
            session.paused = true
            all[board] = session
            return (session, true)
        }
        guard parkedNow else { return session }
        save(board: board)
        if let handler = pauseHandler.withLock({ $0 }) { handler(board) }
        return session
    }

    /// Once per board per launch, when it opens: the saved session comes back unless one is already live.
    public func restore(board: UUID) -> Session? {
        guard let reader = ledger.withLock({ $0 }),
              saves.withLock({ $0.restored.insert(board).inserted }) else { return nil }
        let saved: Session?
        do {
            saved = try saving.sync { try reader.boardSession(pack: Session.pack, board: board) }
                .map { try JSONDecoder().decode(Session.self, from: Data($0.utf8)) }
        } catch {
            Trace.line("\(Session.pack) restore failed board=\(board.uuidString.prefix(8)) error=\(error)")
            return nil
        }
        guard let saved else { return nil }
        let restored = sessions.withLock { all -> Bool in
            guard all[board] == nil else { return false }
            all[board] = saved
            return true
        }
        guard restored else { return nil }
        saves.withLock { $0.saved[board] = saved }
        return saved
    }

    /// A running agent changes the session many times a second; its changes are saved together after this.
    static var saveDelay: TimeInterval { 1 }

    private func save(board: UUID) {
        guard ledger.withLock({ $0 }) != nil, saves.withLock({ $0.queued.insert(board).inserted }) else { return }
        saving.async(after: Self.saveDelay) { [self] in write(board: board) }
    }

    /// Writes the saves still waiting; called as Bicycle quits.
    public func flush() {
        saving.sync { for board in saves.withLock({ $0.queued }) { write(board: board) } }
    }

    /// On `saving` only. Writes nothing when the session is as last saved.
    private func write(board: UUID) {
        saves.withLock { _ = $0.queued.remove(board) }
        let session = sessions.withLock { $0[board] }
        guard saves.withLock({ $0.saved[board] != .some(session) }), let writer = ledger.withLock({ $0 }) else { return }
        do {
            let json = try session.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
            try writer.recordBoardSession(pack: Session.pack, board: board, json: json)
            saves.withLock { $0.saved[board] = .some(session) }
        } catch {
            Trace.line("\(Session.pack) save failed board=\(board.uuidString.prefix(8)) error=\(error)")
        }
    }
}
