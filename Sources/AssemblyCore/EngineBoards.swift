import Foundation
import Base
import RuntimeCore

/// A board's truth lives in `known` and changes only there, so a rename during a save is not
/// overwritten; a deleted board is checked after every wait. While another device holds a board it
/// is read-only here, and a newer cloud copy wins.
@MainActor
public final class EngineBoards {
    public enum ClaimOutcome: Equatable, Sendable {
        /// `cloudNewer`: reopen from the cloud's copy.
        case editing(cloudNewer: Bool)
        case heldElsewhere(holder: String)
        case unclaimed
    }

    public struct Loaded: Sendable {
        public var snapshot: BoardSnapshot
        public var rows: [MemoryConversationLedger.Row]
    }

    public let storage: any BoardStorage
    public var cloud: CloudBoardStore?
    public var debounce: Duration = .milliseconds(500)
    /// `false`: a change is only marked and saved by `flush()` (tests).
    public var autosave = true
    public var namer: (@Sendable ([ConversationMessage]) async -> String?)?
    /// Fires when the list changed without the page asking: a first save or a naming.
    public var onRenamed: (@MainActor () async -> Void)?
    public var onSyncState: (@MainActor (UUID, BoardSyncState, String?) -> Void)?
    /// The engine reopens the board from the cloud.
    public var onCloudNewer: (@MainActor (UUID) async -> Void)?
    /// The cloud keeps a claim 90 s.
    public var renewEvery: Duration = .seconds(30)
    /// A board in use keeps its turns in memory after a save; others are read back from storage when next used.
    public var inUse: @MainActor (UUID) -> Bool = { _ in true }

    private let ledger: MemoryConversationLedger
    private let document: @MainActor (UUID) -> [CanvasObject]?
    private let now: @Sendable () -> Date

    private var known: [UUID: BoardSnapshot] = [:]
    /// `nil` value with autosave off.
    private var pending: [UUID: Task<Void, Never>?] = [:]
    private var saving: Set<UUID> = []
    private var dirty: Set<UUID> = []
    private var deleted: Set<UUID> = []
    private var namingTried: Set<UUID> = []
    private var naming: [UUID: Task<Void, Never>] = [:]
    private var hydrated: Set<UUID> = []
    private var savedSeq: [UUID: Int64] = [:]
    /// A quota.
    private var cloudStopped: Set<UUID> = []
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    /// Two boards saving at once would otherwise lose a row.
    private var indexBusy = false
    private var indexWaiters: [CheckedContinuation<Void, Never>] = []
    private var cloudList: [UUID: CloudBoardStore.Meta] = [:]
    private var syncState: [UUID: BoardSyncState] = [:]
    private var holders: [UUID: String] = [:]
    private var localHolders: [UUID: String] = [:]
    private var claimed: Set<UUID> = []
    /// Shared boards shown read-only: never saved or claimed.
    private var previews: [UUID: (slug: String, board: CloudBoardStore.PublicBoard)] = [:]
    private var renewing: Task<Void, Never>?

    /// `document` `nil`: not open.
    public init(storage: any BoardStorage, ledger: MemoryConversationLedger,
                document: @escaping @MainActor (UUID) -> [CanvasObject]?,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage
        self.ledger = ledger
        self.document = document
        self.now = now
    }

    // MARK: Claims

    /// Held by a remote device on this host: speech and listening are its, but turns still run here.
    public func isReadOnly(_ boardID: UUID) -> Bool {
        syncState[boardID] == .heldElsewhere && localHolders[boardID] == nil
    }

    public func hold(_ boardID: UUID, holder: String?) {
        guard holder != nil || localHolders[boardID] != nil else { return }
        localHolders[boardID] = holder
        tell(boardID, holder == nil ? .editing : .heldElsewhere, holder: holder)
        Trace.line("boards: \(boardID.uuidString.prefix(8)) held by \(holder ?? "this host")")
    }

    public func state(_ boardID: UUID) -> (state: BoardSyncState, holder: String?)? {
        syncState[boardID].map { ($0, holders[boardID]) }
    }

    private func tell(_ boardID: UUID, _ state: BoardSyncState, holder: String? = nil) {
        guard syncState[boardID] != state || holders[boardID] != holder else { return }
        syncState[boardID] = state
        holders[boardID] = holder
        onSyncState?(boardID, state, holder)
    }

    public func claim(_ boardID: UUID, takeOver: Bool = false) async -> ClaimOutcome {
        guard let cloud, cloud.device != nil, !deleted.contains(boardID), previews[boardID] == nil else { return .unclaimed }
        let short = boardID.uuidString.prefix(8)
        do {
            switch try await cloud.claim(boardID, takeOver: takeOver) {
            case let .held(revision):
                claimed.insert(boardID)
                let synced = await syncedRevision(boardID)
                tell(boardID, cloudStopped.contains(boardID) ? .tooLarge : .editing)
                startRenewing()
                let newer = (revision ?? 0) > (synced ?? 0)
                Trace.line("boards: claimed \(short)\(takeOver ? " (took over)" : "")"
                           + " cloud=\(revision.map(String.init) ?? "-") synced=\(synced.map(String.init) ?? "-")")
                return .editing(cloudNewer: newer)
            case let .heldElsewhere(holder):
                claimed.remove(boardID)
                tell(boardID, .heldElsewhere, holder: holder)
                Trace.line("boards: \(short) is open on \(holder); read-only here")
                return .heldElsewhere(holder: holder)
            }
        } catch {
            Trace.line("boards: claim \(short) failed: \(error.localizedDescription)")
            return .unclaimed
        }
    }

    public func release(_ boardID: UUID) async {
        guard claimed.remove(boardID) != nil, let cloud else { return }
        do { try await cloud.release(boardID) } catch {
            Trace.line("boards: release \(boardID.uuidString.prefix(8)) failed: \(error.localizedDescription)")
        }
    }

    private func syncedRevision(_ boardID: UUID) async -> Int? {
        if let held = known[boardID] { return held.cloudRevision }
        return (try? await storage.readSnapshot(boardID))?.cloudRevision
    }

    private func startRenewing() {
        guard renewing == nil else { return }
        let every = renewEvery
        renewing = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await sleepWithoutStalling(for: every) } catch { return }
                guard let self else { return }
                for id in self.claimed.sorted(by: { $0.uuidString < $1.uuidString }) where self.inUse(id) {
                    _ = await self.claim(id)
                }
            }
        }
    }

    /// Not its files; the next `load` reads it again.
    public func forget(_ boardID: UUID) {
        if let waiting = pending.removeValue(forKey: boardID) { waiting?.cancel() }
        dirty.remove(boardID)
        known[boardID] = nil
        hydrated.remove(boardID)
        savedSeq[boardID] = nil
        previews[boardID] = nil
        ledger.evict(boardID: boardID)
    }

    // MARK: Shared boards

    public func previewSlug(_ boardID: UUID) -> String? { previews[boardID]?.slug }

    /// The account's own board for a link: its copy, or the owner's original.
    public func ownBoard(forSlug slug: String) async -> UUID? {
        guard let cloud, let metas = try? await cloud.list() else { return nil }
        return metas.first { $0.copiedFrom == slug }?.boardID ?? metas.first { $0.publicSlug == slug }?.boardID
    }

    /// Held in memory only, as a preview.
    public func preview(_ board: CloudBoardStore.PublicBoard, slug: String) -> Loaded {
        let id = board.snapshot.boardID
        previews[id] = (slug, board)
        known[id] = board.snapshot
        let rows = BlobBoardStorage.rows(board.ledger, boardID: id)
        hydrate(id, rows: rows)
        return Loaded(snapshot: board.snapshot, rows: rows)
    }

    /// Copies a preview into the account under a new id; returns the id of the account's copy.
    public func copyPreview(_ boardID: UUID) async throws -> UUID {
        guard let cloud, let (slug, board) = previews[boardID] else {
            throw CloudBoardStore.Failure(what: "copy", status: 0, body: "not a shared board")
        }
        let newID = UUID()
        let (snapshot, ledger) = BoardCopy.copy(snapshot: board.snapshot, ledger: board.ledger, to: newID)
        switch try await cloud.copyPublicBoard(slug, snapshot: snapshot, ledger: ledger) {
        case .copied:
            Trace.line("boards: copied \(slug) to \(newID.uuidString.prefix(8))")
            return newID
        case let .alreadyCopied(existing):
            Trace.line("boards: \(slug) was already copied to \(existing.uuidString.prefix(8))")
            return existing
        }
    }

    /// The board is saved to the cloud first, so the link has something to show.
    public func setPublic(_ boardID: UUID, _ isPublic: Bool) async throws {
        guard let cloud else { throw CloudBoardStore.Failure(what: "share", status: 0, body: "board sync is off") }
        await save(boardID)
        _ = try await cloud.setVisibility(boardID, public: isPublic)
    }

    // MARK: Saving

    public func changed(_ boardID: UUID) {
        guard !deleted.contains(boardID), previews[boardID] == nil else { return }
        if let waiting = pending[boardID] { waiting?.cancel() }
        guard autosave else {
            pending[boardID] = .some(nil)
            return
        }
        let wait = debounce
        pending[boardID] = Task { @MainActor [weak self] in
            // Sliced on WASI: a pending debounce must not hold shorter sleeps.
            do { try await sleepWithoutStalling(for: wait) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.pending[boardID] = nil
            await self.save(boardID)
        }
    }

    /// Returns once no save is in flight or waiting, including re-saves and namings in flight.
    public func flush() async {
        while true {
            for task in Array(naming.values) { await task.value }
            let waiting = Array(pending.keys)
            for id in waiting {
                if let task = pending.removeValue(forKey: id) { task?.cancel() }
                await save(id)
            }
            if !saving.isEmpty {
                await withCheckedContinuation { idleWaiters.append($0) }
            }
            if pending.isEmpty, saving.isEmpty, naming.isEmpty {
                sweep()
                return
            }
        }
    }

    /// A save asked for while one is in flight runs right after it.
    public func save(_ boardID: UUID) async {
        guard !deleted.contains(boardID), previews[boardID] == nil else { return }
        guard !saving.contains(boardID) else {
            dirty.insert(boardID)
            return
        }
        saving.insert(boardID)
        repeat {
            dirty.remove(boardID)
            await performSave(boardID)
        } while dirty.contains(boardID) && !deleted.contains(boardID)
        dirty.remove(boardID)
        saving.remove(boardID)
        sweep()
        if saving.isEmpty {
            let waiters = idleWaiters
            idleWaiters = []
            for waiter in waiters { waiter.resume() }
        }
    }

    private func sweep() {
        for id in hydrated where !inUse(id) && pending[id] == nil && !saving.contains(id) && !dirty.contains(id)
            && savedSeq[id] == ledger.lastSeq(boardID: id) {
            ledger.evict(boardID: id)
            hydrated.remove(id)
        }
    }

    @discardableResult
    private func update(_ boardID: UUID, _ change: (inout BoardSnapshot) -> Void) -> BoardSnapshot? {
        guard !deleted.contains(boardID), var snapshot = known[boardID] else { return nil }
        change(&snapshot)
        known[boardID] = snapshot
        return snapshot
    }

    /// Once, ahead of any rows written since.
    public func hydrate(_ boardID: UUID, rows: [MemoryConversationLedger.Row]) {
        guard !hydrated.contains(boardID), !deleted.contains(boardID) else { return }
        ledger.restore(rows, boardID: boardID)
        hydrated.insert(boardID)
    }

    public func ensureRows(_ boardID: UUID) async {
        guard !hydrated.contains(boardID), !deleted.contains(boardID) else { return }
        let events = (try? await storage.readLedger(boardID)) ?? []
        hydrate(boardID, rows: BlobBoardStorage.rows(events, boardID: boardID))
    }

    private func performSave(_ boardID: UUID) async {
        let short = boardID.uuidString.prefix(8)
        if known[boardID] == nil {
            let stored = try? await storage.readSnapshot(boardID)
            guard !deleted.contains(boardID) else { return }
            if known[boardID] == nil { known[boardID] = stored ?? BoardSnapshot(boardID: boardID, updatedAt: "") }
        }
        await ensureRows(boardID)
        let objects = document(boardID)?.sorted { $0.id < $1.id }
        let stamp = BoardTime.string(now())
        guard let snapshot = update(boardID, { snapshot in
            if let objects { snapshot.objects = objects }
            snapshot.revision += 1
            snapshot.updatedAt = stamp
        }) else { return }
        let rows = ledger.rows(boardID: boardID)
        let journal = rows.map(BlobBoardStorage.journalRow)
        var listed = false
        do {
            try await storage.writeSnapshot(snapshot)
            try await storage.writeLedger(journal, boardID: boardID)
            guard await stillThere(boardID) else { return }
            savedSeq[boardID] = rows.last?.seq ?? 0
            listed = try await writeIndex(boardID)
            Trace.line("boards: saved \(short) revision=\(snapshot.revision)"
                       + " objects=\(snapshot.objects.count) turns=\(rows.count)")
        } catch {
            Trace.line("boards: save \(short) failed: \(error)")
            return
        }
        if listed { await onRenamed?() }
        if cloud != nil { await sync(boardID, rows: rows) }
    }

    /// False when the board was deleted meanwhile; what the write put back is removed again.
    private func stillThere(_ boardID: UUID) async -> Bool {
        guard deleted.contains(boardID) else { return true }
        try? await storage.delete(boardID)
        Trace.line("boards: \(boardID.uuidString.prefix(8)) was deleted during its save; removed again")
        return false
    }

    /// True when the board was not listed before.
    @discardableResult
    private func writeIndex(_ boardID: UUID) async throws -> Bool {
        try await withIndex { entries in
            let before = entries.count
            entries.removeAll { $0.boardID == boardID }
            let isNew = entries.count == before
            guard !self.deleted.contains(boardID), let snapshot = self.known[boardID] else { return false }
            entries.append(BoardIndexEntry(snapshot))
            return isNew
        }
    }

    private func withIndex<T>(_ change: @MainActor (inout [BoardIndexEntry]) -> T) async throws -> T {
        while indexBusy { await withCheckedContinuation { indexWaiters.append($0) } }
        indexBusy = true
        defer {
            indexBusy = false
            if !indexWaiters.isEmpty { indexWaiters.removeFirst().resume() }
        }
        var entries = (try? await storage.readIndex()) ?? []
        let result = change(&entries)
        try await storage.writeIndex(entries)
        return result
    }

    // MARK: Cloud sync

    /// A second 429 is left for the next save.
    private func busyRetry<T>(_ request: () async throws -> T) async throws -> T {
        do {
            return try await request()
        } catch let failure as CloudBoardStore.Failure where failure.isBusy {
            let wait = min(max(failure.retryAfter ?? 1, 0), 30)
            Trace.line("boards: cloud busy; retrying once in \(wait) s")
            try await sleepWithoutStalling(seconds: wait)
            return try await request()
        }
    }

    /// A conflict means the cloud's copy is newer: it wins and the board reopens from it. A board another device holds is not synced.
    private func sync(_ id: UUID, rows: [MemoryConversationLedger.Row]) async {
        guard let cloud, !cloudStopped.contains(id), !isReadOnly(id), let snapshot = known[id] else { return }
        let short = id.uuidString.prefix(8)
        do {
            let result = try await busyRetry { try await cloud.put(snapshot, ifMatch: snapshot.cloudRevision) }
            guard !deleted.contains(id) else { return }
            guard case let .saved(meta) = result else {
                if case let .conflict(current) = result {
                    Trace.line("boards: cloud conflict \(short) local=\(snapshot.cloudRevision.map(String.init) ?? "new")"
                               + " cloud=\(current.map(String.init) ?? "?"); the cloud's copy wins")
                }
                await onCloudNewer?(id)
                return
            }
            update(id) { $0.cloudRevision = meta.revision }
            try await appendLedger(id, rows: rows, cloud: cloud)
            guard let synced = known[id], !deleted.contains(id) else { return }
            try await storage.writeSnapshot(synced)
            guard await stillThere(id) else { return }
            try await writeIndex(id)
            if syncState[id] == .uploadFailed || syncState[id] == nil, cloud.device != nil { tell(id, .editing) }
            Trace.line("boards: cloud saved \(short) revision=\(meta.revision) ledger=\(synced.cloudLedgerSeq)")
        } catch let failure as CloudBoardStore.Failure where failure.isClaimed {
            claimed.remove(id)
            tell(id, .heldElsewhere, holder: failure.holder)
            Trace.line("boards: cloud refused \(short): open on \(failure.holder); read-only here")
        } catch let failure as CloudBoardStore.Failure where failure.isTooLarge {
            cloudStopped.insert(id)
            tell(id, .tooLarge)
            Trace.line("boards: \(short) is over the cloud's size limit; not syncing it again this session")
        } catch let failure as CloudBoardStore.Failure where failure.isQuota {
            cloudStopped.insert(id)
            Trace.line("boards: cloud refused \(short) (\(failure.body.prefix(120))); not syncing it again this session")
        } catch {
            tell(id, .uploadFailed)
            Trace.line("boards: cloud sync \(short) failed: \(error.localizedDescription)")
        }
    }

    private static func unsent(_ row: MemoryConversationLedger.Row, _ snapshot: BoardSnapshot) -> Bool {
        if row.seq > snapshot.cloudLedgerSeq { return true }
        guard row.spokenID != nil else { return false }
        return snapshot.cloudSpokenSent[String(row.seq)] != BlobBoardStorage.textHash(row.text)
    }

    /// A 404 `PUT`s the board and tries once more.
    private func appendLedger(_ id: UUID, rows: [MemoryConversationLedger.Row], cloud: CloudBoardStore) async throws {
        guard let snapshot = known[id] else { return }
        let unsent = rows.filter { Self.unsent($0, snapshot) }
        guard !unsent.isEmpty else { return }
        let bySeq = Dictionary(unsent.map { ($0.seq, $0) }, uniquingKeysWith: { _, last in last })
        let record: @Sendable (ArraySlice<JournalEvent>, String?) async -> Void = { @MainActor [weak self] sent, cursor in
            self?.update(id) { snapshot in
                for event in sent {
                    guard let seq = event.id, let row = bySeq[seq] else { continue }
                    snapshot.cloudLedgerSeq = max(snapshot.cloudLedgerSeq, seq)
                    if row.spokenID != nil { snapshot.cloudSpokenSent[String(seq)] = BlobBoardStorage.textHash(row.text) }
                }
                if let cursor { snapshot.cloudLedgerCursor = cursor }
            }
        }
        do {
            let events = unsent.map(BlobBoardStorage.journalRow)
            try await busyRetry { try await cloud.appendLedger(id, rows: events, sent: record) }
        } catch let failure as CloudBoardStore.Failure where failure.isNotFound {
            guard !deleted.contains(id), let current = known[id] else { return }
            Trace.line("boards: cloud has no \(id.uuidString.prefix(8)) for its ledger; storing it first")
            if case let .saved(meta) = try await busyRetry({ try await cloud.put(current, ifMatch: nil) }) {
                update(id) { $0.cloudRevision = meta.revision }
            }
            guard !deleted.contains(id), let after = known[id] else { return }
            let left = unsent.filter { Self.unsent($0, after) }.map(BlobBoardStorage.journalRow)
            try await busyRetry { try await cloud.appendLedger(id, rows: left, sent: record) }
        }
    }

    // MARK: Listing

    /// A board the cloud holds newer, or only there, shows the cloud's title and time.
    /// The list as the `boards` command carries it: grouped by `SessionListVM` when any board has a folder.
    public func listCommand() async -> CoreCommand {
        let list = await list()
        guard list.contains(where: { $0.folder != nil }) else { return .boards(list) }
        let groups = SessionListVM(listings: list, currentID: nil, now: now()).groups
        return .boards(list, sections: groups.map { BoardSection(folder: $0.path, name: $0.name, boardIDs: $0.rows.map(\.id)) })
    }

    public func list() async -> [BoardListing] {
        var byID: [UUID: BoardListing] = [:]
        var cloudRevisions: [UUID: Int?] = [:]
        do {
            for entry in try await storage.readIndex() where !deleted.contains(entry.boardID) {
                byID[entry.boardID] = entry.listing
                cloudRevisions[entry.boardID] = entry.cloudRevision
            }
        } catch {
            Trace.line("boards: index does not read: \(error)")
        }
        if let cloud {
            do {
                let metas = try await cloud.list()
                cloudList = Dictionary(metas.map { ($0.boardID, $0) }, uniquingKeysWith: { first, _ in first })
                for meta in metas where !deleted.contains(meta.boardID) {
                    let local = byID[meta.boardID]
                    let localCloud = cloudRevisions[meta.boardID] ?? nil
                    if local == nil || meta.revision > (localCloud ?? 0) {
                        byID[meta.boardID] = BoardListing(
                            boardID: meta.boardID, title: meta.title.isEmpty ? (local?.title ?? "") : meta.title,
                            updatedAt: BoardTime.normalised(meta.updatedAt), islandCount: local?.islandCount ?? 0)
                    }
                    byID[meta.boardID]?.publicSlug = meta.publicSlug
                }
            } catch {
                Trace.line("boards: cloud list failed: \(error.localizedDescription)")
            }
        }
        return byID.values.filter { !deleted.contains($0.boardID) }.sorted {
            BoardTime.isLater($0.updatedAt, than: $1.updatedAt)
                || ($0.updatedAt == $1.updatedAt && $0.boardID.uuidString < $1.boardID.uuidString)
        }
    }

    // MARK: Loading

    public func load(_ boardID: UUID, fromCloud: Bool = true) async -> Loaded? {
        guard !deleted.contains(boardID) else { return nil }
        var snapshot: BoardSnapshot?
        var events: [JournalEvent] = []
        do {
            snapshot = try await storage.readSnapshot(boardID)
            if snapshot != nil { events = try await storage.readLedger(boardID) }
        } catch {
            Trace.line("boards: \(boardID.uuidString.prefix(8)) does not read: \(error)")
        }
        if let cloud, fromCloud, !deleted.contains(boardID) {
            do {
                // Work that never reached the cloud is not kept.
                if let remote = try await cloud.get(boardID),
                   snapshot == nil || remote.meta.revision > (snapshot?.cloudRevision ?? 0) {
                    let (remoteEvents, cursor) = try await cloud.ledger(boardID)
                    guard !deleted.contains(boardID) else { return nil }
                    let rows = BlobBoardStorage.rows(remoteEvents, boardID: boardID)
                    var adopted = remote.snapshot
                    adopted.cloudRevision = remote.meta.revision
                    adopted.cloudLedgerSeq = rows.map(\.seq).max() ?? 0
                    adopted.cloudSpokenSent = Dictionary(
                        rows.filter { $0.spokenID != nil }.map { (String($0.seq), BlobBoardStorage.textHash($0.text)) },
                        uniquingKeysWith: { _, last in last })
                    adopted.cloudLedgerCursor = cursor
                    snapshot = adopted
                    events = rows.map(BlobBoardStorage.journalRow)
                    known[boardID] = adopted
                    try await storage.writeSnapshot(adopted)
                    try await storage.writeLedger(events, boardID: boardID)
                    guard await stillThere(boardID) else { return nil }
                    try await writeIndex(boardID)
                    Trace.line("boards: opened \(boardID.uuidString.prefix(8)) from the cloud revision=\(remote.meta.revision)")
                }
            } catch {
                Trace.line("boards: cloud open \(boardID.uuidString.prefix(8)) failed: \(error.localizedDescription)")
            }
        }
        guard var snapshot, !deleted.contains(boardID) else { return nil }
        if let held = known[boardID], held.titledByPerson || !held.title.isEmpty {
            snapshot.title = held.title
            snapshot.titledByPerson = held.titledByPerson
        }
        known[boardID] = snapshot
        return Loaded(snapshot: snapshot, rows: BlobBoardStorage.rows(events, boardID: boardID))
    }

    public func title(_ boardID: UUID) -> String { known[boardID]?.title ?? "" }

    // MARK: Rename, delete

    /// The core never names it again. A cloud-only board is read from the cloud first.
    public func rename(_ boardID: UUID, title: String) async {
        let title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
        guard !deleted.contains(boardID) else { return }
        if known[boardID] == nil, let stored = try? await storage.readSnapshot(boardID), known[boardID] == nil {
            known[boardID] = stored
        }
        if known[boardID] == nil, document(boardID) == nil, cloud != nil {
            _ = await load(boardID, fromCloud: true)
        }
        guard !deleted.contains(boardID) else { return }
        if known[boardID] == nil, document(boardID) != nil {
            known[boardID] = BoardSnapshot(boardID: boardID, updatedAt: "")
        }
        guard update(boardID, { snapshot in
            snapshot.title = title
            snapshot.titledByPerson = true
        }) != nil else {
            Trace.line("boards: rename of \(boardID.uuidString.prefix(8)), which is not stored; ignored")
            return
        }
        namingTried.insert(boardID)
        await save(boardID)
    }

    /// The cloud has no delete route yet: its copy stays, unlisted this session.
    public func delete(_ boardID: UUID) async {
        await release(boardID)
        deleted.insert(boardID)
        if let waiting = pending.removeValue(forKey: boardID) { waiting?.cancel() }
        naming.removeValue(forKey: boardID)?.cancel()
        dirty.remove(boardID)
        known[boardID] = nil
        hydrated.remove(boardID)
        do {
            try await storage.delete(boardID)
            try await withIndex { entries in entries.removeAll { $0.boardID == boardID } }
            Trace.line("boards: deleted \(boardID.uuidString.prefix(8))")
        } catch {
            Trace.line("boards: delete \(boardID.uuidString.prefix(8)) failed: \(error)")
        }
    }

    // MARK: Naming

    /// Once, by `BoardNaming` (the Mac's rules).
    public func considerNaming(_ boardID: UUID) {
        guard let namer, !namingTried.contains(boardID), !deleted.contains(boardID),
              (known[boardID]?.title ?? "").isEmpty, known[boardID]?.titledByPerson != true else { return }
        let turns = ledger.rows(boardID: boardID).map { row in
            ConversationMessage(role: row.speaker == .user ? .user : .assistant, text: row.text)
        }
        guard turns.contains(where: { $0.role == .user && BoardNaming.isSubstantiveTurn($0.text) }) else { return }
        namingTried.insert(boardID)
        naming[boardID] = Task { @MainActor [weak self] in
            let name = await namer(turns)
            guard let self else { return }
            self.naming[boardID] = nil
            guard let name, !self.deleted.contains(boardID) else { return }
            if self.known[boardID] == nil { self.known[boardID] = BoardSnapshot(boardID: boardID, updatedAt: "") }
            guard self.known[boardID]?.title.isEmpty == true, self.known[boardID]?.titledByPerson != true else { return }
            self.update(boardID) { $0.title = name }
            Trace.line("boards: named \(boardID.uuidString.prefix(8)) \"\(name)\"")
            await self.save(boardID)
            await self.onRenamed?()
        }
    }

    /// The Mac's `BoardNamer` prompt and cleaning. `nil` on any failure or a generic name.
    public static func modelNamer(models: any ModelCalling,
                                  route: @escaping @Sendable () -> (credential: VoiceCredential, model: String))
        -> @Sendable ([ConversationMessage]) async -> String? {
        { turns in
            let (credential, model) = route()
            guard let request = try? VoiceRequest.buildClassifierRequest(
                credential: credential, model: model,
                instructions: "You name conversations. Reply with one JSON object only.",
                message: BoardNaming.prompt(for: turns), purpose: "board-namer") else { return nil }
            let result = await ModelTrace.$purpose.withValue("board-namer") {
                await models.call(ModelCall(request: request, wireFormat: credential.wireFormat, authorize: nil))
            }
            guard case let .success(reply) = result,
                  let raw = BoardNaming.name(fromJSONAnswer: reply.text),
                  let name = BoardNaming.normalise(raw), !BoardNaming.isGenericName(name) else {
                Trace.line("boards: naming skipped")
                return nil
            }
            return name
        }
    }
}
