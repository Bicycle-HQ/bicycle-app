import Foundation
import Base
import Synchronization

/// Boards are the host's; the sync only reads one out and hands one in.
@MainActor
public protocol BoardSyncHost: AnyObject {
    /// Archived ones included.
    func syncedBoardIDs() -> Set<UUID>
    func exportBoard(_ id: UUID) async -> HostBoard?
    /// Returns the host's number for the last turn row it wrote (0 with none), or `nil` when it did not take it.
    func adoptBoard(_ board: HostBoard) async -> Int64?
}

/// A conflicting `PUT` is never written over: the cloud's copy is newer. A board this host deleted is not pulled back. Failures are traced, never thrown.
@MainActor
public final class HostBoardSync {
    public struct Book: Codable, Equatable, Sendable {
        public var revision: Int = 0
        /// `nil`: never stored.
        public var cloudRevision: Int?
        /// In this host's numbering.
        public var cloudLedgerSeq: Int64 = 0
        public var cloudLedgerCursor: String?

        public init(revision: Int = 0, cloudRevision: Int? = nil, cloudLedgerSeq: Int64 = 0,
                    cloudLedgerCursor: String? = nil) {
            self.revision = revision
            self.cloudRevision = cloudRevision
            self.cloudLedgerSeq = cloudLedgerSeq
            self.cloudLedgerCursor = cloudLedgerCursor
        }
    }

    public static let booksKey = "board-sync/books.json"

    public let cloud: CloudBoardStore
    private let blobs: any BlobStore
    private weak var host: (any BoardSyncHost)?
    public var debounce: Duration = .milliseconds(500)
    /// `false`: a change is only marked and pushed by `flush()` (tests).
    public var autosave = true
    public var canSync: @MainActor () -> Bool = { true }

    private var books: [UUID: Book]?
    private var pending: [UUID: Task<Void, Never>?] = [:]
    private var pushing: Set<UUID> = []
    private var dirty: Set<UUID> = []
    /// A quota, or too large.
    private var stopped: Set<UUID> = []
    /// Asked again on the next push.
    public private(set) var heldElsewhere: [UUID: String] = [:]
    private var pull: Task<[UUID], Never>?
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    public init(cloud: CloudBoardStore, books: any BlobStore, host: any BoardSyncHost) {
        self.cloud = cloud
        self.blobs = books
        self.host = host
    }

    // MARK: Push

    public func changed(_ boardID: UUID) {
        if let waiting = pending[boardID] { waiting?.cancel() }
        guard autosave else {
            pending[boardID] = .some(nil)
            return
        }
        let wait = debounce
        pending[boardID] = Task { @MainActor [weak self] in
            do { try await sleepWithoutStalling(for: wait) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pending[boardID] = nil
            await self.push(boardID)
        }
    }

    public func flush() async {
        while true {
            for id in Array(pending.keys) {
                if let task = pending.removeValue(forKey: id) { task?.cancel() }
                await push(id)
            }
            if !pushing.isEmpty { await withCheckedContinuation { idleWaiters.append($0) } }
            if pending.isEmpty, pushing.isEmpty { return }
        }
    }

    /// A push asked for while one is in flight runs right after it.
    public func push(_ boardID: UUID) async {
        guard !pushing.contains(boardID) else {
            dirty.insert(boardID)
            return
        }
        pushing.insert(boardID)
        repeat {
            dirty.remove(boardID)
            await performPush(boardID)
        } while dirty.contains(boardID)
        pushing.remove(boardID)
        if pushing.isEmpty {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    private func performPush(_ id: UUID) async {
        let short = id.uuidString.prefix(8)
        guard canSync(), !stopped.contains(id), let host, let board = await host.exportBoard(id) else { return }
        var book = await loadBooks()[id] ?? Book()
        var snapshot = board.snapshot
        snapshot.boardID = id
        snapshot.revision = book.revision + 1
        snapshot.cloudRevision = book.cloudRevision
        snapshot.cloudLedgerSeq = book.cloudLedgerSeq
        snapshot.cloudLedgerCursor = book.cloudLedgerCursor
        do {
            if cloud.device != nil, case let .heldElsewhere(holder) = try await cloud.claim(id) {
                heldElsewhere[id] = holder
                Trace.line("board-sync: \(short) is open on \(holder); not pushed")
                return
            }
            heldElsewhere[id] = nil
            let result = try await busyRetry { try await cloud.put(snapshot, ifMatch: book.cloudRevision) }
            if case let .conflict(current) = result {
                Trace.line("board-sync: cloud conflict \(short) local=\(book.cloudRevision.map(String.init) ?? "new")"
                           + " cloud=\(current.map(String.init) ?? "?"); the cloud's copy is newer and stays")
                return
            }
            book.revision = snapshot.revision
            if case let .saved(meta) = result { book.cloudRevision = meta.revision }
            try await appendLedger(id, rows: board.ledger, snapshot: snapshot, book: &book)
            await store(book, for: id)
            Trace.line("board-sync: pushed \(short) revision=\(book.cloudRevision.map(String.init) ?? "-")"
                       + " ledger=\(book.cloudLedgerSeq)")
        } catch let failure as CloudBoardStore.Failure where failure.isClaimed {
            heldElsewhere[id] = failure.holder
            await store(book, for: id)
            Trace.line("board-sync: cloud refused \(short): open on \(failure.holder); not pushed")
        } catch let failure as CloudBoardStore.Failure where failure.isQuota || failure.isTooLarge {
            stopped.insert(id)
            Trace.line("board-sync: cloud refused \(short) (\(failure.body.prefix(120))); not syncing it again this session")
        } catch {
            await store(book, for: id)
            Trace.line("board-sync: push \(short) failed: \(error.localizedDescription)")
        }
    }

    /// A 404 `PUT`s the board and tries once more.
    private func appendLedger(_ id: UUID, rows: [JournalEvent], snapshot: BoardSnapshot, book: inout Book) async throws {
        let unsent = rows.filter { ($0.id ?? 0) > book.cloudLedgerSeq }
        guard !unsent.isEmpty else { return }
        let progress = Progress()
        let record: @Sendable (ArraySlice<JournalEvent>, String?) async -> Void = { sent, cursor in
            progress.note(sent.compactMap(\.id).max(), cursor)
        }
        defer {
            if let seq = progress.seq { book.cloudLedgerSeq = max(book.cloudLedgerSeq, seq) }
            if let cursor = progress.cursor { book.cloudLedgerCursor = cursor }
        }
        do {
            try await busyRetry { try await cloud.appendLedger(id, rows: unsent, sent: record) }
        } catch let failure as CloudBoardStore.Failure where failure.isNotFound {
            Trace.line("board-sync: cloud has no \(id.uuidString.prefix(8)) for its ledger; storing it first")
            if case let .saved(meta) = try await busyRetry({ try await cloud.put(snapshot, ifMatch: nil) }) {
                book.cloudRevision = meta.revision
            }
            let done = progress.seq ?? 0
            let left = unsent.filter { ($0.id ?? 0) > done }
            try await busyRetry { try await cloud.appendLedger(id, rows: left, sent: record) }
        }
    }

    private final class Progress: Sendable {
        private struct State { var seq: Int64?; var cursor: String? }
        private let state = Mutex(State())
        var seq: Int64? { state.withLock { $0.seq } }
        var cursor: String? { state.withLock { $0.cursor } }
        func note(_ seq: Int64?, _ cursor: String?) {
            state.withLock { state in
                if let seq { state.seq = max(state.seq ?? 0, seq) }
                if let cursor { state.cursor = cursor }
            }
        }
    }

    // MARK: Pull

    /// One pull at a time: a second call waits for the first.
    @discardableResult
    public func pullMissing() async -> [UUID] {
        if let pull { return await pull.value }
        let task = Task { @MainActor [weak self] () -> [UUID] in
            await self?.performPull() ?? []
        }
        pull = task
        let result = await task.value
        pull = nil
        return result
    }

    private func performPull() async -> [UUID] {
        guard canSync(), let host else { return [] }
        let metas: [CloudBoardStore.Meta]
        do {
            metas = try await cloud.list()
        } catch {
            Trace.line("board-sync: cloud list failed: \(error.localizedDescription)")
            return []
        }
        var known = await loadBooks()
        var pulled: [UUID] = []
        for meta in metas {
            let id = meta.boardID
            guard known[id] == nil, !stopped.contains(id), !host.syncedBoardIDs().contains(id) else { continue }
            do {
                guard let remote = try await cloud.get(id) else { continue }
                let (events, cursor) = try await cloud.ledger(id)
                var snapshot = remote.snapshot
                snapshot.boardID = id
                if snapshot.title.isEmpty, !meta.title.isEmpty { snapshot.title = meta.title }
                guard let seq = await host.adoptBoard(HostBoard(snapshot: snapshot,
                                                                ledger: MacBoardSnapshot.ledger(events))) else {
                    Trace.line("board-sync: host did not take \(id.uuidString.prefix(8))")
                    continue
                }
                let book = Book(revision: snapshot.revision, cloudRevision: remote.meta.revision,
                                cloudLedgerSeq: seq, cloudLedgerCursor: cursor)
                known[id] = book
                await store(book, for: id)
                pulled.append(id)
                Trace.line("board-sync: pulled \(id.uuidString.prefix(8)) revision=\(remote.meta.revision)"
                           + " objects=\(snapshot.objects.count) turns=\(events.count)")
            } catch {
                Trace.line("board-sync: pull \(id.uuidString.prefix(8)) failed: \(error.localizedDescription)")
            }
        }
        return pulled
    }

    // MARK: Bookkeeping

    public func book(_ id: UUID) async -> Book? { await loadBooks()[id] }

    private func loadBooks() async -> [UUID: Book] {
        if let books { return books }
        var loaded: [UUID: Book] = [:]
        do {
            if let data = try await blobs.read(Self.booksKey) {
                let rows = try JSONDecoder().decode([String: Book].self, from: data)
                for (key, book) in rows { if let id = UUID(uuidString: key) { loaded[id] = book } }
            }
        } catch {
            Trace.line("board-sync: books do not read: \(error)")
        }
        if let books { return books }
        books = loaded
        return loaded
    }

    private func store(_ book: Book, for id: UUID) async {
        var all = await loadBooks()
        all[id] = book
        books = all
        let rows = Dictionary(uniqueKeysWithValues: all.map { ($0.key.uuidString, $0.value) })
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try await blobs.write(try encoder.encode(rows), key: Self.booksKey)
        } catch {
            Trace.line("board-sync: books not written: \(error)")
        }
    }

    private func busyRetry<T>(_ request: () async throws -> T) async throws -> T {
        do {
            return try await request()
        } catch let failure as CloudBoardStore.Failure where failure.isBusy {
            let wait = min(max(failure.retryAfter ?? 1, 0), 30)
            Trace.line("board-sync: cloud busy; retrying once in \(wait) s")
            try await sleepWithoutStalling(seconds: wait)
            return try await request()
        }
    }
}
