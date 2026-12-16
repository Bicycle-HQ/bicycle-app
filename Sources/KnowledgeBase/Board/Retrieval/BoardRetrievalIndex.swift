import Base
import Foundation

/// Keeps the board index current, off the voice path. `submit` returns at once; one background
/// worker applies writes in order and, between writes, embeds the open board's chunks, then its
/// repository owners'.
public final class BoardRetrievalIndex: @unchecked Sendable {
    public enum Operation: Sendable {
        case upsert(BoardRetrievalSource)
        case replaceKind(boardID: UUID, kind: BoardSourceKind, sources: [BoardRetrievalSource])
        case remove(boardID: UUID, sourceIDs: [String])
        /// Board open: load the embedder, drop working-memory sources, index the older memory table and project documents.
        case warm(boardID: UUID, repoPath: String? = nil)
        /// Unchanged files cost only their read; deleted and renamed ones leave the index.
        case scanDocuments(boardID: UUID, repoPath: String)
        /// Only boards created this way are ever warmed or scanned.
        case create(boardID: UUID, repoPath: String?)
        /// Clear Board with its memory: remove every source, then index as `create` does.
        case reset(boardID: UUID, repoPath: String?)
    }

    public let store: any BoardChunkStore
    public let embedder: any BoardTextEmbedding
    public let cache: BoardVectorCache
    /// `nil` leaves the lexical lane on the disk table.
    public let lexicalCache: (any BoardLexicalCaching)?
    public let chunker: BoardChunker
    private let embedBatchSize: Int
    private let documents: @Sendable (UUID, String) -> [BoardRetrievalSource]
    private let code: @Sendable (UUID, String) -> [BoardRetrievalSource]
    private let trace: @Sendable (String) -> Void
    /// The RAG switch, read at every write. Off, nothing is submitted.
    private let isEnabled: @Sendable () -> Bool
    /// Stops the worker while `embedder.prepare()` fails, keeping the queue; `resume()` restarts it.
    private let waitsForEmbedder: Bool
    private var toldWaiting = false

    private let lock = NSLock()
    private var queue: [Operation] = []
    private var running = false
    private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    private var preferredBoard: UUID?
    private var versions: [UUID: Int] = [:]
    private var creatingBoards: Set<UUID> = []
    /// Boards first indexed when they opened; their progress does not hold Talk.
    private var backgroundBoards: Set<UUID> = []
    private var openBoard: UUID?
    /// Only the latest build clears its entry, so a build a reset superseded does not open Talk early.
    private var keywordBuilds: [UUID: Int] = [:]
    private var nextKeywordBuild = 0
    /// A second warm of the same open board is skipped: the scan is seconds of work that would land on the first turn.
    private var lastWarmed: (board: UUID, repoPath: String?)?
    private var keywordTasks: [Task<Void, Never>] = []
    /// A rescan of these boards' documents waits until Talk closes; `deferredScans` holds the folder to rescan.
    private var talkBoards: Set<UUID> = []
    private var deferredScans: [UUID: String] = [:]
    /// Isolate at once: a global outage back-off plus a per-chunk back-off.
    private var outageAttempts = 0
    private var outageRetryAt: ContinuousClock.Instant?
    private var chunkFailures: [Int64: ChunkFailure] = [:]
    /// A submitted write cancels it, so writes are applied during a back-off.
    private var backoffSleeper: Task<Void, Never>?
    /// Resolves a board to the repository owners its queries also read, overlay first. Injected by Work.
    private var resolveOwners: @Sendable (UUID, String?) -> [UUID]
    /// Resolves a board to the repository source IDs its overlay removed, as `RepoOverlay.shadow` does. Injected by Work.
    private var resolveHidden: @Sendable (UUID, String?) -> Set<String> = { _, _ in [] }
    private var boardFolders: [UUID: String] = [:]
    private var resolvedOwners: [UUID: [UUID]] = [:]
    private var openOwners: [UUID] = []

    /// Moves when the board's indexed content changes; an unchanged rewrite does not move it.
    public func version(boardID: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return versions[boardID, default: 0]
    }

    private func contentChanged(boardID: UUID, removedChunks: [Int64] = []) {
        cache.remove(boardID: boardID, ids: removedChunks)
        lexicalCache?.remove(boardID: boardID, ids: removedChunks)
        lock.lock(); versions[boardID, default: 0] += 1; lock.unlock()
    }

    private func removeSources(boardID: UUID, sourceIDs: [String]) throws {
        let removed = try store.boardChunkIDs(boardID: boardID, sourceIDs: sourceIDs)
        try store.removeBoardSources(boardID: boardID, sourceIDs: sourceIDs)
        contentChanged(boardID: boardID, removedChunks: removed)
    }

    /// `embedder` is the indexing instance; the retriever has its own so a query never waits behind
    /// a rebuild.
    public init(store: any BoardChunkStore, embedder: any BoardTextEmbedding,
                cache: BoardVectorCache = BoardVectorCache(),
                lexicalCache: (any BoardLexicalCaching)? = nil,
                chunker: BoardChunker = .standard,
                embedBatchSize: Int = 32,
                isEnabled: @escaping @Sendable () -> Bool = { true },
                waitsForEmbedder: Bool = false,
                documents: @escaping @Sendable (UUID, String) -> [BoardRetrievalSource] = {
                    ProjectDocuments.sources(boardID: $0, repoPath: $1)
                },
                code: @escaping @Sendable (UUID, String) -> [BoardRetrievalSource] = {
                    ProjectCode.sources(boardID: $0, repoPath: $1)
                },
                knowledgeOwners: @escaping @Sendable (UUID, String?) -> [UUID] = { _, _ in [] },
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.resolveOwners = knowledgeOwners
        self.store = store
        self.embedder = embedder
        self.code = code
        self.cache = cache
        self.lexicalCache = lexicalCache
        self.chunker = chunker
        self.embedBatchSize = max(1, embedBatchSize)
        self.documents = documents
        self.trace = trace
        self.isEnabled = isEnabled
        self.waitsForEmbedder = waitsForEmbedder
    }

    public func submit(_ operation: Operation) { enqueue(operation, first: false) }

    public func setKnowledgeOwners(_ resolve: @escaping @Sendable (UUID, String?) -> [UUID]) {
        lock.lock(); resolveOwners = resolve; resolvedOwners = [:]; lock.unlock()
    }

    public func setHiddenSources(_ resolve: @escaping @Sendable (UUID, String?) -> Set<String>) {
        lock.lock(); resolveHidden = resolve; lock.unlock()
    }

    /// Read on every query: `overlay.json` changes after each overlay run.
    public func hiddenSources(boardID: UUID) -> Set<String> {
        lock.lock()
        let resolve = resolveHidden
        let folder = boardFolders[boardID]
        lock.unlock()
        return resolve(boardID, folder)
    }

    public func knowledgeOwners(boardID: UUID) -> [UUID] {
        lock.lock()
        if let cached = resolvedOwners[boardID] { lock.unlock(); return cached }
        let resolve = resolveOwners
        let folder = boardFolders[boardID]
        lock.unlock()
        var seen: Set<UUID> = [boardID]
        let owners = resolve(boardID, folder).filter { seen.insert($0).inserted }
        lock.lock(); resolvedOwners[boardID] = owners; lock.unlock()
        return owners
    }

    private func noteFolder(_ boardID: UUID, _ repoPath: String?) {
        guard let repoPath, !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        lock.lock()
        if boardFolders[boardID] != repoPath { resolvedOwners[boardID] = nil }
        boardFolders[boardID] = repoPath
        lock.unlock()
    }

    private func warmOwners(of boardID: UUID) {
        lock.lock(); resolvedOwners[boardID] = nil; lock.unlock()
        let owners = knowledgeOwners(boardID: boardID)
        lock.lock()
        let released = openOwners.filter { !owners.contains($0) }
        openOwners = owners
        lock.unlock()
        guard let lexicalCache else { return }
        released.forEach { lexicalCache.release(boardID: $0) }
        guard !owners.isEmpty else { return }
        let task = Task.detached(priority: .utility) { owners.forEach { lexicalCache.preload(boardID: $0) } }
        lock.lock(); keywordTasks.append(task); lock.unlock()
    }

    private func enqueue(_ operation: Operation, first: Bool) {
        guard isEnabled() else { return }
        lock.lock()
        if first { queue.insert(operation, at: 0) } else { queue.append(operation) }
        switch operation {
        case let .create(boardID, _), let .reset(boardID, _): creatingBoards.insert(boardID)
        default: break
        }
        let start = !running
        running = true
        let sleeper = backoffSleeper
        lock.unlock()
        // A worker sleeping through a back-off wakes to apply the write, then sleeps for the rest of the wait.
        sleeper?.cancel()
        if start {
            Task.detached(priority: .utility) { [self] in await self.work() }
        }
    }

    public func upsert(_ source: BoardRetrievalSource) { submit(.upsert(source)) }

    public func resume() {
        guard isEnabled() else { return }
        lock.lock()
        let start = !running
        running = true
        toldWaiting = false
        lock.unlock()
        if start {
            Task.detached(priority: .utility) { [self] in await self.work() }
        }
    }

    public func ingest(memories: [BoardMemory], boardID: UUID) {
        for source in BoardRetrievalSource.memories(memories, boardID: boardID) {
            submit(.upsert(source))
        }
    }

    /// The open board's warm goes ahead of the queue and replaces any queued warm. A repeated warm is skipped unless `force`.
    public func warm(boardID: UUID, repoPath: String? = nil, force: Bool = false) {
        // Only the open board is embedded; set now so the worker switches before its next batch.
        lock.lock(); preferredBoard = boardID; lock.unlock()
        noteFolder(boardID, repoPath)
        open(boardID: boardID)
        guard isEnabled() else { return }
        warmOwners(of: boardID)
        lock.lock()
        let repeated = !force && lastWarmed?.board == boardID && lastWarmed?.repoPath == repoPath
        if !repeated {
            lastWarmed = (boardID, repoPath)
            queue.removeAll { if case .warm = $0 { true } else { false } }
        }
        lock.unlock()
        if repeated {
            trace("board retrieval warm skipped board=\(boardID.uuidString.prefix(8)): already warmed while open")
            return
        }
        enqueue(.warm(boardID: boardID, repoPath: repoPath), first: true)
    }

    private func isWarmTarget(_ boardID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return lastWarmed?.board == boardID
    }

    /// Built on its own task, not the worker: the worker stops while waiting for the embedding
    /// model, and keyword search must still work then.
    private func open(boardID: UUID) {
        guard isEnabled(), let lexicalCache else { return }
        lock.lock()
        let previous = openBoard
        openBoard = boardID
        if let previous, previous != boardID { keywordBuilds[previous] = nil }
        lock.unlock()
        if let previous, previous != boardID { lexicalCache.release(boardID: previous) }
        guard let build = beginKeywordBuild(boardID, force: false) else { return }
        let task = Task.detached(priority: .userInitiated) { [self] in self.buildKeywordIndex(boardID, build: build) }
        lock.lock(); keywordTasks.append(task); lock.unlock()
    }

    private func beginKeywordBuild(_ boardID: UUID, force: Bool) -> Int? {
        guard let lexicalCache else { return nil }
        let built = lexicalCache.isResident(boardID: boardID)
        lock.lock(); defer { lock.unlock() }
        guard openBoard == boardID, !built, force || keywordBuilds[boardID] == nil else { return nil }
        nextKeywordBuild += 1
        keywordBuilds[boardID] = nextKeywordBuild
        return nextKeywordBuild
    }

    /// Nothing is embedded until a board opens.
    public func leaveOpenBoard() {
        lock.lock()
        let previous = openBoard
        openBoard = nil
        preferredBoard = nil
        lastWarmed = nil
        if let previous { keywordBuilds[previous] = nil }
        let owners = openOwners
        openOwners = []
        lock.unlock()
        if let previous { lexicalCache?.release(boardID: previous) }
        owners.forEach { lexicalCache?.release(boardID: $0) }
    }

    public func create(boardID: UUID, repoPath: String? = nil) {
        noteFolder(boardID, repoPath)
        submit(.create(boardID: boardID, repoPath: repoPath))
    }

    /// Clear Board with its memory: empty the board's index and rebuild it as for a new board.
    public func reset(boardID: UUID, repoPath: String? = nil) {
        submit(.reset(boardID: boardID, repoPath: repoPath))
    }

    public func scanDocuments(boardID: UUID, repoPath: String) {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        submit(.scanDocuments(boardID: boardID, repoPath: repoPath))
    }

    public func talkOpened(boardID: UUID) {
        lock.lock(); talkBoards.insert(boardID); lock.unlock()
    }

    public func talkClosed(boardID: UUID) {
        lock.lock()
        talkBoards.remove(boardID)
        let repoPath = deferredScans.removeValue(forKey: boardID)
        lock.unlock()
        guard let repoPath else { return }
        trace("board retrieval documents board=\(boardID.uuidString.prefix(8)) rescan: Talk closed")
        scanDocuments(boardID: boardID, repoPath: repoPath)
    }

    private func deferScanIfTalkOpen(boardID: UUID, repoPath: String) -> Bool {
        lock.lock()
        guard talkBoards.contains(boardID) else { lock.unlock(); return false }
        let first = deferredScans.updateValue(repoPath, forKey: boardID) == nil
        lock.unlock()
        if first {
            trace("board retrieval documents board=\(boardID.uuidString.prefix(8)) deferred: Talk open")
        }
        return true
    }

    /// For tests and the benchmark; the app never waits on the index.
    public func drain() async {
        await drainWorker()
        for build in takeKeywordTasks() { await build.value }
    }

    private func takeKeywordTasks() -> [Task<Void, Never>] {
        lock.lock(); defer { lock.unlock() }
        let builds = keywordTasks
        keywordTasks = []
        return builds
    }

    private func drainWorker() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            // A worker in back-off with every write applied is idle until its wait ends.
            if running, backoffSleeper == nil || !queue.isEmpty {
                idleWaiters.append(continuation)
                lock.unlock()
            } else {
                lock.unlock()
                continuation.resume()
            }
        }
    }

    // MARK: - Worker

    /// Created boards and the preferred board's L2 and Talk documents run at `.userInitiated`; the
    /// rest at `.utility`.
    private func work() async {
        while true {
            if waitsForEmbedder, !embedder.prepare() {
                waitForEmbedder().forEach { $0.resume() }
                return
            }
            if let operation = next() {
                await run(at: priority(of: operation)) { self.apply(operation) }
                continue
            }
            // Every wait keeps the worker alive; a write submitted during the wait wakes it.
            if let wait = outageWait() {
                await sleepThroughBackoff(wait)
                continue
            }
            if let batch = pendingBatch() {
                switch await run(at: priority(of: batch), { self.embed(batch) }) {
                case .embedded: await Task.yield()
                case .outage: break
                }
                continue
            }
            if outageWait() != nil { continue }
            if let wait = chunkBackoffWait() {
                await sleepThroughBackoff(wait)
                continue
            }
            if let waiters = finishIfIdle() {
                waiters.forEach { $0.resume() }
                return
            }
        }
    }

    private func run<T: Sendable>(at priority: TaskPriority, _ step: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: priority, operation: step).value
    }

    private func priority(of operation: Operation) -> TaskPriority {
        switch operation {
        case .create, .reset: return .userInitiated
        // Module notes and source files are background work, even on a board being created.
        case let .upsert(source) where Self.isBackgroundKind(source.kind): return .utility
        default: break
        }
        lock.lock(); defer { lock.unlock() }
        return creatingBoards.contains(Self.boardID(of: operation)) ? .userInitiated : .utility
    }

    private func priority(of batch: PendingBatch) -> TaskPriority {
        lock.lock(); defer { lock.unlock() }
        let boards = Set(batch.chunks.map(\.boardID))
        let queued = Set(queue.map(Self.boardID(of:)))
        creatingBoards = creatingBoards.filter { boards.contains($0) || queued.contains($0) }
        let urgent = batch.chunks.contains { chunk in
            !Self.isBackgroundKind(chunk.kind)
                && (creatingBoards.contains(chunk.boardID) || (chunk.boardID == preferredBoard
                    && ((batch.documentsFirst && chunk.kind == .doc) || chunk.isL2)))
        }
        return urgent ? .userInitiated : .utility
    }

    static func isBackgroundKind(_ kind: BoardSourceKind) -> Bool {
        kind == .subsystem || kind == .flow || kind == .code
    }

    private func waitForEmbedder() -> [CheckedContinuation<Void, Never>] {
        lock.lock()
        running = false
        let waiters = idleWaiters
        idleWaiters = []
        let tell = !toldWaiting
        toldWaiting = true
        let queued = queue.count
        lock.unlock()
        if tell { trace("board retrieval waiting for the embedding model; \(queued) write(s) held") }
        return waiters
    }

    private func finishIfIdle() -> [CheckedContinuation<Void, Never>]? {
        lock.lock(); defer { lock.unlock() }
        guard queue.isEmpty else { return nil }
        running = false
        creatingBoards = []
        let waiters = idleWaiters
        idleWaiters = []
        return waiters
    }

    private func next() -> Operation? {
        lock.lock(); defer { lock.unlock() }
        return queue.isEmpty ? nil : queue.removeFirst()
    }

    private func apply(_ operation: Operation) {
        defer { publishProgress(boardID: Self.boardID(of: operation)) }
        do {
            switch operation {
            case let .upsert(source):
                try write(source)
            case let .replaceKind(boardID, kind, sources):
                try replace(boardID: boardID, kind: kind, sources: sources)
            case let .remove(boardID, sourceIDs):
                try removeSources(boardID: boardID, sourceIDs: sourceIDs)
            case let .create(boardID, repoPath):
                try store.markBoardIndexed(boardID: boardID)
                try warmBoard(boardID, repoPath: repoPath, firstIndex: true)
            case let .reset(boardID, repoPath):
                var sourceIDs: [String] = []
                for kind in BoardSourceKind.allCases {
                    sourceIDs += try store.boardSourceIDs(boardID: boardID, kind: kind)
                }
                if !sourceIDs.isEmpty { try removeSources(boardID: boardID, sourceIDs: sourceIDs) }
                cache.invalidate(boardID: boardID)
                // Dropped with the vectors and, when open, rebuilt before the refill so the refill reaches it write-through.
                lexicalCache?.invalidate(boardID: boardID)
                contentChanged(boardID: boardID)
                if let build = beginKeywordBuild(boardID, force: true) {
                    buildKeywordIndex(boardID, build: build)
                }
                try store.markBoardIndexed(boardID: boardID)
                try warmBoard(boardID, repoPath: repoPath, firstIndex: true)
            case let .warm(boardID, repoPath):
                // A board with no index is indexed on open in the background; Talk is not held. A
                // board whose `create` or `reset` is still queued counts as created: Talk waits for
                // it.
                lock.lock(); let creating = creatingBoards.contains(boardID); lock.unlock()
                // A never-indexed board is scanned even with Talk open; an indexed one rescans when Talk closes.
                let firstIndex = try !store.isBoardIndexed(boardID: boardID)
                if !creating, firstIndex {
                    lock.lock(); backgroundBoards.insert(boardID); lock.unlock()
                    try store.markBoardIndexed(boardID: boardID)
                    trace("board retrieval indexing board=\(boardID.uuidString) on open")
                }
                try warmBoard(boardID, repoPath: repoPath, whileOpen: true, firstIndex: firstIndex)
            case let .scanDocuments(boardID, repoPath):
                guard try store.isBoardIndexed(boardID: boardID) else { return }
                try scan(boardID: boardID, repoPath: repoPath, firstIndex: false)
            }
        } catch {
            trace("board retrieval index write failed — \(error.localizedDescription)")
        }
    }

    private func warmBoard(_ boardID: UUID, repoPath: String?, whileOpen: Bool = false,
                           firstIndex: Bool) throws {
        // The preferred board changes only when a write is submitted, never when a queued write is applied.
        embedder.prepare()
        // The working memory is in every prompt, so it is not retrieved.
        try replace(boardID: boardID, kind: .workingMemory, sources: [])
        for source in BoardRetrievalSource.memories(try store.allBoardMemories(boardID: boardID),
                                                    boardID: boardID) {
            try write(source)
        }
        if let repoPath, !repoPath.trimmingCharacters(in: .whitespaces).isEmpty {
            if whileOpen, !isWarmTarget(boardID) {
                trace("board retrieval scan skipped board=\(boardID.uuidString.prefix(8)): board no longer open")
                return
            }
            try scan(boardID: boardID, repoPath: repoPath, firstIndex: firstIndex)
        }
    }

    /// Progress reports pending while it builds, which holds Talk. A board left meanwhile is not built.
    private func buildKeywordIndex(_ boardID: UUID, build: Int) {
        guard let lexicalCache else { return }
        lock.lock()
        let isOpen = openBoard == boardID
        lock.unlock()
        if isOpen {
            publishProgress(boardID: boardID, probeEmbedder: false)
            lexicalCache.preload(boardID: boardID)
        }
        lock.lock()
        if keywordBuilds[boardID] == build { keywordBuilds[boardID] = nil }
        lock.unlock()
        publishProgress(boardID: boardID, probeEmbedder: false)
    }

    private static func boardID(of operation: Operation) -> UUID {
        switch operation {
        case let .upsert(source): return source.boardID
        case let .replaceKind(boardID, _, _), let .remove(boardID, _), let .warm(boardID, _),
             let .scanDocuments(boardID, _), let .create(boardID, _), let .reset(boardID, _):
            return boardID
        }
    }

    @discardableResult
    private func replace(boardID: UUID, kind: BoardSourceKind, sources: [BoardRetrievalSource],
                         interrupted: () -> Bool = { false }) throws -> Bool {
        let keep = Set(sources.map(\.sourceID))
        let stale = try store.boardSourceIDs(boardID: boardID, kind: kind).filter { !keep.contains($0) }
        if !stale.isEmpty {
            try removeSources(boardID: boardID, sourceIDs: stale)
        }
        for source in sources {
            if interrupted() { return false }
            try write(source)
        }
        return true
    }

    /// Source files reach only the keyword index. A rescan is held while Talk is open, since it
    /// starves the re-ranker's budget.
    private func scan(boardID: UUID, repoPath: String, firstIndex: Bool) throws {
        let started = Date()
        let interrupted: () -> Bool = { [self] in
            !firstIndex && deferScanIfTalkOpen(boardID: boardID, repoPath: repoPath)
        }
        if interrupted() { return }
        let sources = documents(boardID, repoPath)
        if interrupted() { return }
        guard try replace(boardID: boardID, kind: .doc, sources: sources, interrupted: interrupted) else { return }
        if interrupted() { return }
        let files = code(boardID, repoPath)
        if interrupted() { return }
        guard try replace(boardID: boardID, kind: .code, sources: files, interrupted: interrupted) else { return }
        trace("board retrieval documents board=\(boardID.uuidString.prefix(8)) files=\(sources.count) "
              + "code=\(files.count) " + String(format: "took=%.2fs", Date().timeIntervalSince(started)))
    }

    private func write(_ source: BoardRetrievalSource) throws {
        // An unchanged source is not chunked again.
        if try store.boardSourceContentHash(boardID: source.boardID, sourceID: source.sourceID)
            == source.contentHash { return }
        let pieces = Self.pieces(of: source, chunker: chunker)
        guard !pieces.isEmpty else {
            try removeSources(boardID: source.boardID, sourceIDs: [source.sourceID])
            return
        }
        let replaced = try store.boardChunkIDs(boardID: source.boardID, sourceIDs: [source.sourceID])
        if try store.upsertBoardSource(source, chunks: pieces) {
            contentChanged(boardID: source.boardID, removedChunks: replaced)
            // Write-through after the old chunks left. A build that starts later reads this write itself.
            if let lexicalCache, lexicalCache.tracksChanges(boardID: source.boardID) {
                lexicalCache.upsert(boardID: source.boardID,
                                    chunks: try store.boardChunks(boardID: source.boardID, sourceID: source.sourceID))
            }
        }
    }

    /// Markdown chunks carry their path and heading chain; everything else is chunked plainly.
    static func pieces(of source: BoardRetrievalSource, chunker: BoardChunker) -> [String] {
        switch source.kind {
        case .doc, .record, .overview, .source, .subsystem, .flow, .code:
            return chunker.headedChunks(source.text, label: source.locator.isEmpty ? source.title : source.locator,
                                        omittingTitle: source.title)
        case .memory, .workingMemory, .island:
            return chunker.chunks(source.text)
        }
    }

    private struct PendingBatch: Sendable {
        let chunks: [BoardChunk]
        let revision: String
        /// The preferred board's Talk share was not reached when the batch was picked: its
        /// documents are urgent.
        var documentsFirst = true
        var knowledgeOwner: UUID? = nil
    }

    /// Only the open board's chunks are embedded, documents first until Talk's share, then L2; then
    /// its repository owners'. A failed store read is an outage.
    private func pendingBatch() -> PendingBatch? {
        lock.lock()
        let preferred = preferredBoard
        let owners = openOwners
        let now = ContinuousClock.now
        let excluded = Set(chunkFailures.compactMap { $0.value.retryAt > now ? $0.key : nil })
        lock.unlock()
        guard let preferred else { return nil }
        guard embedder.prepare() else {
            publishProgress(boardID: preferred, semanticAvailable: false)
            return nil
        }
        let revision = embedder.revision
        do {
            // Documents go first only until Talk's share; if the progress read fails, documents go first.
            let progress = (try? store.boardEmbeddingProgress(boardID: preferred, revision: revision)) ?? nil
            let documentsFirst = progress.map { !$0.talkReady } ?? true
            let pending = try store.boardChunksNeedingEmbedding(
                preferring: preferred, revision: revision, limit: embedBatchSize, documentsFirst: documentsFirst,
                excluding: excluded)
            if !pending.isEmpty {
                return PendingBatch(chunks: pending, revision: revision, documentsFirst: documentsFirst)
            }
            for owner in owners {
                let shared = try store.boardChunksNeedingEmbedding(
                    preferring: owner, revision: revision, limit: embedBatchSize, documentsFirst: false,
                    excluding: excluded)
                if !shared.isEmpty {
                    return PendingBatch(chunks: shared, revision: revision, documentsFirst: documentsFirst,
                                        knowledgeOwner: owner)
                }
            }
            return nil
        } catch {
            recordOutage(error: error)
            return nil
        }
    }

    // MARK: - Failures

    enum EmbedOutcome: Sendable {
        case embedded
        case outage
    }

    struct ChunkFailure: Sendable {
        let boardID: UUID
        var attempts: Int
        var retryAt: ContinuousClock.Instant
    }

    /// Embedded after a batch fails, to tell an outage (fails too) from unreadable chunks (succeeds).
    static let canaryText = "ok"
    static let firstRetryWait: Duration = .seconds(30)
    static let longestRetryWait: Duration = .seconds(300)
    static let chunkAttemptsBeforeGivingUp = 3

    /// 30 s, doubling, at most 5 min.
    static func retryWait(afterAttempt attempt: Int) -> Duration {
        var wait = firstRetryWait
        for _ in 1..<max(1, attempt) where wait < longestRetryWait { wait = wait * 2 }
        return min(wait, longestRetryWait)
    }

    struct UnreadableText: LocalizedError {
        var errorDescription: String? { "the embedder returned no vector for a non-empty text" }
    }

    private func recordOutage(error: any Error) {
        lock.lock()
        outageAttempts += 1
        let attempt = outageAttempts
        let wait = Self.retryWait(afterAttempt: attempt)
        outageRetryAt = ContinuousClock.now + wait
        lock.unlock()
        trace("board retrieval embedding outage attempt=\(attempt) retry in \(wait.components.seconds)s — "
              + error.localizedDescription)
    }

    private func endOutage() {
        lock.lock(); outageAttempts = 0; outageRetryAt = nil; lock.unlock()
    }

    private func outageWait() -> Duration? {
        lock.lock(); defer { lock.unlock() }
        guard let retryAt = outageRetryAt else { return nil }
        let now = ContinuousClock.now
        return retryAt > now ? retryAt - now : nil
    }

    private func recordChunkFailure(_ chunk: BoardChunk, error: any Error) -> Int {
        lock.lock()
        var failure = chunkFailures[chunk.id]
            ?? ChunkFailure(boardID: chunk.boardID, attempts: 0, retryAt: ContinuousClock.now)
        failure.attempts += 1
        let wait = Self.retryWait(afterAttempt: failure.attempts)
        failure.retryAt = ContinuousClock.now + wait
        chunkFailures[chunk.id] = failure
        lock.unlock()
        trace("board retrieval chunk failed alone attempt=\(failure.attempts) source=\(chunk.sourceID) "
              + "locator=\(chunk.locator) retry in \(wait.components.seconds)s — \(error.localizedDescription)")
        return failure.attempts
    }

    /// Entries whose wait is over were handed out already, so they are dropped.
    private func chunkBackoffWait() -> Duration? {
        lock.lock(); defer { lock.unlock() }
        guard let preferred = preferredBoard else { return nil }
        let now = ContinuousClock.now
        let mine = chunkFailures.filter { $0.value.boardID == preferred }
        for (id, failure) in mine where failure.retryAt <= now { chunkFailures[id] = nil }
        guard let earliest = mine.values.map(\.retryAt).filter({ $0 > now }).min() else { return nil }
        return earliest - now
    }

    private func sleepThroughBackoff(_ wait: Duration) async {
        let started: (sleeper: Task<Void, Never>, waiters: [CheckedContinuation<Void, Never>])? = lock.withLock {
            guard queue.isEmpty else { return nil }
            let sleeper = Task<Void, Never> { try? await sleepWithoutStalling(for: wait) }
            backoffSleeper = sleeper
            let waiters = idleWaiters
            idleWaiters = []
            return (sleeper, waiters)
        }
        guard let started else { return }
        started.waiters.forEach { $0.resume() }
        await started.sleeper.value
        lock.withLock { backoffSleeper = nil }
    }

    /// A blank text gets the empty vector (the embedder returns nil for it on purpose).
    private func embedTexts(_ texts: [String]) -> Result<[[Float]], any Error> {
        do {
            let out = try embedder.vectors(for: texts)
            guard out.count == texts.count else { throw UnreadableText() }
            var vectors: [[Float]] = []
            for (text, vector) in zip(texts, out) {
                if let vector {
                    vectors.append(vector)
                } else if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    vectors.append([])
                } else {
                    throw UnreadableText()
                }
            }
            return .success(vectors)
        } catch {
            return .failure(error)
        }
    }

    /// On a batch failure a canary is embedded: if it fails the embedder is out (global back-off);
    /// else texts are retried one at a time and a chunk failing a third time gets the empty vector.
    private func embed(_ batch: PendingBatch) -> EmbedOutcome {
        let pending = batch.chunks
        let revision = batch.revision
        do {
            let keys = pending.map(\.embeddingKey)
            var vectors = try store.boardVectors(forEmbeddingKeys: keys, revision: revision)
            var texts: [String] = []
            var textKeys: [String] = []
            for (chunk, key) in zip(pending, keys) where vectors[key] == nil && !textKeys.contains(key) {
                texts.append(chunk.embeddingText)
                textKeys.append(key)
            }
            var failed: [String: any Error] = [:]
            if !texts.isEmpty {
                switch embedTexts(texts) {
                case let .success(embedded):
                    for (key, vector) in zip(textKeys, embedded) { vectors[key] = vector }
                case let .failure(batchError):
                    if case let .failure(error) = embedTexts([Self.canaryText]) {
                        recordOutage(error: error)
                        return .outage
                    }
                    trace("board retrieval embed batch failed; embedding its \(texts.count) text(s) one at a time — "
                          + batchError.localizedDescription)
                    for (text, key) in zip(texts, textKeys) {
                        switch embedTexts([text]) {
                        case let .success(embedded): vectors[key] = embedded.first ?? []
                        case let .failure(error): failed[key] = error
                        }
                    }
                }
            }
            var givenUp: Set<Int64> = []
            for chunk in pending {
                guard let error = failed[chunk.embeddingKey] else { continue }
                if recordChunkFailure(chunk, error: error) >= Self.chunkAttemptsBeforeGivingUp {
                    givenUp.insert(chunk.id)
                    trace("board retrieval embedding gave up on chunk source=\(chunk.sourceID) "
                          + "locator=\(chunk.locator) after \(Self.chunkAttemptsBeforeGivingUp) failures alone; "
                          + "stored as unreadable — \(error.localizedDescription)")
                }
            }
            var done: [(chunk: BoardChunk, row: BoardChunkEmbedding)] = []
            for (chunk, key) in zip(pending, keys) {
                if let vector = vectors[key] {
                    done.append((chunk, BoardChunkEmbedding(chunkID: chunk.id, embeddingKey: key, vector: vector)))
                } else if givenUp.contains(chunk.id) {
                    done.append((chunk, BoardChunkEmbedding(chunkID: chunk.id, embeddingKey: key, vector: [])))
                }
            }
            try store.storeBoardChunkEmbeddings(done.map(\.row), revision: revision)
            lock.lock()
            for (chunk, _) in done { chunkFailures[chunk.id] = nil }
            lock.unlock()
            var added: [UUID: [(id: Int64, vector: [Float])]] = [:]
            for (chunk, row) in done where !row.vector.isEmpty {
                added[chunk.boardID, default: []].append((chunk.id, row.vector))
            }
            for (boardID, rows) in added { cache.upsert(boardID: boardID, revision: revision, rows: rows) }
            if let owner = batch.knowledgeOwner {
                trace("board retrieval embed owner=\(owner.uuidString.prefix(8)) chunks=\(done.count)")
            }
            for boardID in Set(pending.map(\.boardID)) { publishProgress(boardID: boardID) }
            endOutage()
            return .embedded
        } catch {
            recordOutage(error: error)
            return .outage
        }
    }

    // MARK: - Progress

    private var progressHandler: (@Sendable (UUID, BoardEmbeddingProgress) -> Void)?

    /// The app holds Talk until half the board's document chunks are embedded.
    public var onProgress: (@Sendable (UUID, BoardEmbeddingProgress) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return progressHandler }
        set { lock.lock(); progressHandler = newValue; lock.unlock() }
    }

    /// - Parameter probeEmbedder: false off the worker; reads whether the model is loaded instead of loading it.
    private func publishProgress(boardID: UUID, semanticAvailable: Bool = true, probeEmbedder: Bool = true) {
        // Only the open board is embedded, so only its progress is published.
        lock.lock(); let isPreferred = preferredBoard == boardID; lock.unlock()
        guard isPreferred, let handler = onProgress,
              var progress = try? store.boardEmbeddingProgress(boardID: boardID, revision: embedder.revision)
        else { return }
        progress.semanticAvailable = semanticAvailable && (probeEmbedder ? embedder.prepare() : embedder.isReady)
        lock.lock()
        progress.holdsTalk = !backgroundBoards.contains(boardID)
        progress.keywordIndexPending = keywordBuilds[boardID] != nil
        lock.unlock()
        handler(boardID, progress)
    }
}

// MARK: - The app's handle

public final class BoardRetrievalService: Sendable {
    public let index: BoardRetrievalIndex
    public let queryEmbedder: any BoardTextEmbedding
    public let cache: BoardVectorCache
    public let lexicalCache: (any BoardLexicalCaching)?
    private let trace: @Sendable (String) -> Void
    private let queryWarmUp = QueryWarmUp()

    public init(store: any BoardChunkStore, indexEmbedder: any BoardTextEmbedding,
                queryEmbedder: any BoardTextEmbedding, cache: BoardVectorCache = BoardVectorCache(),
                lexicalCache: (any BoardLexicalCaching)? = nil,
                isEnabled: @escaping @Sendable () -> Bool = { true }, waitsForEmbedder: Bool = false,
                documents: @escaping @Sendable (UUID, String) -> [BoardRetrievalSource] = {
                    ProjectDocuments.sources(boardID: $0, repoPath: $1)
                },
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.index = BoardRetrievalIndex(store: store, embedder: indexEmbedder, cache: cache,
                                         lexicalCache: lexicalCache, isEnabled: isEnabled,
                                         waitsForEmbedder: waitsForEmbedder, documents: documents, trace: trace)
        self.queryEmbedder = queryEmbedder
        self.cache = cache
        self.lexicalCache = lexicalCache
        self.trace = trace
    }

    public func warm(boardID: UUID, repoPath: String? = nil, force: Bool = false) {
        index.warm(boardID: boardID, repoPath: repoPath, force: force)
        let queryEmbedder = self.queryEmbedder
        Task.detached(priority: .utility) { queryEmbedder.prepare() }
    }

    /// The open board is indexed in the background; Talk is not held.
    public func switchedOn(openBoard boardID: UUID?, repoPath: String? = nil) {
        index.resume()
        guard let boardID else { return }
        warm(boardID: boardID, repoPath: repoPath, force: true)
    }

    /// Loads vectors off the voice path and embeds a throwaway phrase so the first query skips the cold cost (123 ms vs 11–18).
    public func voiceStarted(boardID: UUID) async {
        let store = index.store
        let cache = self.cache
        let revision = queryEmbedder.revision
        await Task.detached(priority: .userInitiated) { [self] in
            try? cache.preload(boardID: boardID, revision: revision) {
                try store.boardChunkVectors(boardID: boardID, revision: revision)
            }
            warmQueryEmbedder()
        }.value
    }

    public func leaveOpenBoard() {
        index.leaveOpenBoard()
    }

    public func voiceStopped(boardID: UUID) {
        cache.release(boardID: boardID)
        index.talkClosed(boardID: boardID)
    }

    /// Called before the pipeline is built, so its warm already sees Talk open.
    public func talkOpened(boardID: UUID) {
        index.talkOpened(boardID: boardID)
    }

    static let warmUpPhrase = "warm up the query embedder"

    private func warmQueryEmbedder() {
        guard queryEmbedder.prepare(), queryWarmUp.claim() else { return }
        do {
            let timing = try queryEmbedder.warmUp(phrase: Self.warmUpPhrase)
            trace("board retrieval query embedder warm tokenize="
                  + (timing.tokenize.map(BoardRetrievalTiming.ms) ?? "n/a")
                  + " model=\(BoardRetrievalTiming.ms(timing.model)) total=\(BoardRetrievalTiming.ms(timing.total))")
        } catch {
            trace("board retrieval query embedder warm failed — \(error.localizedDescription)")
        }
    }

    /// A failed `prepare()` does not claim it, so the next voice start tries again.
    private final class QueryWarmUp: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return false }
            done = true
            return true
        }
    }

    /// - Parameter knobs: read once per query; `nil` keeps the shipped options.
    public func retriever(boardID: UUID, reranker: any BoardReranking = IdentityBoardReranker(),
                          keywordSearchEnabled: Bool = true,
                          knobs: (@Sendable () -> BoardRetrievalKnobs)? = nil,
                          trace: @escaping @Sendable (String) -> Void = { Trace.line($0) })
        -> any BoardRetrieving {
        var options = BoardRetrievalOptions()
        options.keywordSearchEnabled = keywordSearchEnabled
        let index = self.index
        return BoardRetriever(store: index.store, embedder: queryEmbedder, cache: cache,
                              lexicalCache: lexicalCache,
                              reranker: reranker, options: options, knobs: knobs,
                              knowledgeOwners: { index.knowledgeOwners(boardID: $0) },
                              hiddenSources: { index.hiddenSources(boardID: $0) },
                              trace: trace).scoped(to: boardID)
    }
}

// MARK: - Query

/// Defaults: twenty candidates per lane, eight to the reranker, five passages. No character cap on passage text.
public struct BoardRetrievalOptions: Sendable, Equatable {
    public var lexicalLimit = 20
    public var keywordSearchEnabled = true
    public var semanticLimit = 20
    /// Without it every turn, even "thanks", would pull five passages: real questions' top hit
    /// scores 0.29–0.45, small talk 0.14–0.20.
    public var minimumSimilarity: Float = 0.25
    public var rerankPool = 8
    public var maxPassages = 5
    public var recallPassages = BoardRetriever.recallPassages
    public var maxCharacters = Int.max
    public var fusion = BoardRankFusion()
    /// How long a turn waits for the query's vector before the keyword lane answers alone.
    public var embedBudget: Duration = .milliseconds(150)

    public init() {}
}

public final class BoardRetriever: Sendable {
    public let store: any BoardChunkStore
    public let embedder: any BoardTextEmbedding
    public let cache: BoardVectorCache
    public let lexicalCache: (any BoardLexicalCaching)?
    public let reranker: any BoardReranking
    public let options: BoardRetrievalOptions
    /// Read once per query, so a dev-mode value applies from the next search.
    private let knobs: (@Sendable () -> BoardRetrievalKnobs)?
    private let knowledgeOwners: @Sendable (UUID) -> [UUID]
    private let hiddenSources: @Sendable (UUID) -> Set<String>
    private let trace: @Sendable (String) -> Void

    /// `lexicalCache`: the app always passes one; `nil` (tests, benchmark) keeps the keyword lane on the disk query.
    public init(store: any BoardChunkStore, embedder: any BoardTextEmbedding, cache: BoardVectorCache,
                lexicalCache: (any BoardLexicalCaching)? = nil,
                reranker: any BoardReranking = IdentityBoardReranker(),
                options: BoardRetrievalOptions = BoardRetrievalOptions(),
                knobs: (@Sendable () -> BoardRetrievalKnobs)? = nil,
                knowledgeOwners: @escaping @Sendable (UUID) -> [UUID] = { _ in [] },
                hiddenSources: @escaping @Sendable (UUID) -> Set<String> = { _ in [] },
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.knowledgeOwners = knowledgeOwners
        self.hiddenSources = hiddenSources
        self.store = store
        self.embedder = embedder
        self.cache = cache
        self.lexicalCache = lexicalCache
        self.reranker = reranker
        self.options = options
        self.knobs = knobs
        self.trace = trace
    }

    public func currentOptions() -> BoardRetrievalOptions {
        knobs.map { $0().applied(to: options) } ?? options
    }

    enum PassageCount: Sendable {
        case context
        case recall
        case exactly(Int)

        func resolve(_ options: BoardRetrievalOptions) -> Int {
            switch self {
            case .context: options.maxPassages
            case .recall: options.recallPassages
            case let .exactly(count): count
            }
        }
    }

    public func scoped(to boardID: UUID) -> any BoardRetrieving {
        ScopedBoardRetriever(retriever: self, boardID: boardID)
    }

    public static let recallPassages = 8

    public func retrieve(boardID: UUID, query: String) async throws -> [BoardPassage] {
        try await retrieveTimed(boardID: boardID, query: query, count: .context).passages
    }

    public func recall(boardID: UUID, query: String) async throws -> [BoardPassage] {
        try await retrieveTimed(boardID: boardID, query: query, count: .recall).passages
    }

    public func retrieve(boardID: UUID, query: String, maxPassages: Int) async throws -> [BoardPassage] {
        try await retrieveTimed(boardID: boardID, query: query, maxPassages: maxPassages).passages
    }

    public func retrieveTimed(boardID: UUID, query: String, maxPassages: Int) async throws
        -> (passages: [BoardPassage], timing: BoardRetrievalTiming) {
        try await retrieveTimed(boardID: boardID, query: query, count: .exactly(maxPassages))
    }

    func retrieveTimed(boardID: UUID, query: String, count: PassageCount) async throws
        -> (passages: [BoardPassage], timing: BoardRetrievalTiming) {
        let options = currentOptions()
        let maxPassages = count.resolve(options)
        let clock = ContinuousClock()
        let started = clock.now
        let probe = BoardRetrievalProbe()
        var timing = BoardRetrievalTiming()
        let outcome: Result<[BoardPassage], any Error>
        do {
            outcome = .success(try await BoardRetrievalProbe.$current.withValue(probe) {
                try await ranked(boardID: boardID, query: query, maxPassages: maxPassages,
                                 options: options, clock: clock, timing: &timing)
            })
        } catch {
            outcome = .failure(error)
        }
        timing.total = clock.now - started
        timing.wait = probe.wait
        timing.passages = (try? outcome.get())?.count ?? 0
        trace(timing.line)
        return (try outcome.get(), timing)
    }

    private func ranked(boardID: UUID, query: String, maxPassages: Int, options: BoardRetrievalOptions,
                        clock: ContinuousClock,
                        timing: inout BoardRetrievalTiming) async throws -> [BoardPassage] {
        let query = String(query.prefix(2_000))
        guard query.contains(where: { $0.isLetter || $0.isNumber }) else { return [] }

        let owners = knowledgeOwners(boardID).filter { $0 != boardID }
        async let lexicalLane = timedLexical(boardID: boardID, query: query, options: options, clock: clock)
        // The query is embedded once, while the keyword lane runs, and scanned against the board
        // and each owner.
        async let embedded = queryVector(query, options: options, clock: clock)
        var (lexicalIDs, ftsTime, ftsSource) = try await lexicalLane
        let (vector, embedTime) = await embedded
        var semanticResult = semantic(boardID: boardID, vector: vector, options: options, clock: clock)
        semanticResult.embed = embedTime
        // The repository's overlay and base notes join the board's own candidates, each lane in its
        // own order.
        if !owners.isEmpty {
            var lexicalLists = [lexicalIDs]
            for owner in owners {
                let (ids, time, _) = try await timedLexical(boardID: owner, query: query, options: options,
                                                            clock: clock, ownerLane: true)
                lexicalLists.append(ids)
                ftsTime += time
                let lane = semantic(boardID: owner, vector: vector, options: options, clock: clock)
                semanticResult.hits += lane.hits
                semanticResult.vectors += lane.vectors
                semanticResult.scan += lane.scan
                semanticResult.count += lane.count
            }
            lexicalIDs = Self.interleaved(lexicalLists)
            semanticResult.hits = Array(semanticResult.hits.sorted { $0.similarity > $1.similarity }
                .prefix(options.semanticLimit))
        }
        let semanticHits = semanticResult.hits
        timing.fts = ftsTime
        timing.ftsSource = ftsSource
        timing.embed = semanticResult.embed
        timing.vectors = semanticResult.vectors
        timing.scan = semanticResult.scan
        timing.vectorCount = semanticResult.count

        let fuseStarted = clock.now
        defer { timing.fuse = clock.now - fuseStarted }
        let ids = Array(Set(lexicalIDs).union(semanticHits.map(\.id)))
        guard !ids.isEmpty else { return [] }
        var chunks = Dictionary(uniqueKeysWithValues: try store.boardChunks(ids: ids).map { ($0.id, $0) })
        if !owners.isEmpty { chunks = shadowed(chunks, owners: owners, hidden: hiddenSources(boardID)) }
        let fused = Self.l2First(options.fusion.fuse(lexical: lexicalIDs, semantic: semanticHits, chunks: chunks))
        let pool = Array(fused.prefix(max(options.rerankPool, reranker.candidatePool ?? 0, maxPassages)))
        let mode = reranker.rerankMode
        let modelState = reranker.localModelState
        let rerankStarted = clock.now
        let reranked: [BoardPassage]
        do {
            reranked = try await reranker.rerank(query: query, candidates: pool)
        } catch {
            trace("board retrieval rerank failed; using fused order — \(error.localizedDescription)")
            reranked = pool.markedUnranked()
        }
        let rerankTime = clock.now - rerankStarted
        let kept = BoardRankFusion.select(Self.l2First(reranked), maxPassages: maxPassages,
                                          maxCharacters: options.maxCharacters)
        timing.rerankTop = reranked.topRerankScore
        trace("board rerank mode=\(mode?.rawValue ?? "custom") ms=\(Int(BoardRetrievalTiming.milliseconds(rerankTime)))"
              + " top=\(timing.rerankTop.map { String(format: "%.3f", $0) } ?? "none") kept=\(kept.count)"
              + (kept.anyUnranked ? " unranked" : "")
              + (modelState.map { " model=\($0.rawValue)" } ?? ""))
        return kept
    }

    /// A repository owner's chunk is dropped when an earlier owner holds its source or the overlay
    /// removed it, as `RepoOverlay.shadow` does. The board's own chunks are never dropped.
    private func shadowed(_ chunks: [Int64: BoardChunk], owners: [UUID],
                          hidden: Set<String> = []) -> [Int64: BoardChunk] {
        var holds: [String: Bool] = [:]
        func held(_ owner: UUID, _ sourceID: String) -> Bool {
            let key = owner.uuidString + "|" + sourceID
            if let known = holds[key] { return known }
            let found = ((try? store.boardSourceContentHash(boardID: owner, sourceID: sourceID)) ?? nil) != nil
            holds[key] = found
            return found
        }
        return chunks.filter { _, chunk in
            guard let rank = owners.firstIndex(of: chunk.boardID) else { return true }
            if hidden.contains(chunk.sourceID) { return false }
            return !owners.prefix(rank).contains { held($0, chunk.sourceID) }
        }
    }

    static func interleaved(_ lists: [[Int64]]) -> [Int64] {
        var seen: Set<Int64> = []
        var merged: [Int64] = []
        for rank in 0..<(lists.map(\.count).max() ?? 0) {
            for list in lists where rank < list.count && seen.insert(list[rank]).inserted { merged.append(list[rank]) }
        }
        return merged
    }

    /// Applied before the reranker's pool is cut and again after, so a fallback document fills only slots L2 leaves empty.
    static func l2First(_ passages: [BoardPassage]) -> [BoardPassage] {
        passages.filter(\.chunk.isL2) + passages.filter { !$0.chunk.isL2 }
    }

    /// Only the board's in-memory keyword index answers; the shared disk table's MATCH reads every
    /// board. Not built or throwing: returns nothing, source `off`.
    private func timedLexical(boardID: UUID, query: String, options: BoardRetrievalOptions,
                              clock: ContinuousClock, ownerLane: Bool = false) async throws
        -> ([Int64], Duration, BoardLexicalSource) {
        guard options.keywordSearchEnabled else { return ([], .zero, .off) }
        let started = clock.now
        if ownerLane, lexicalCache == nil {
            let ids = (try? store.lexicalBoardChunkIDs(boardID: boardID, query: query,
                                                       limit: options.lexicalLimit)) ?? []
            return (ids, clock.now - started, .disk)
        }
        guard let lexicalCache else {
            let ids = try store.lexicalBoardChunkIDs(boardID: boardID, query: query, limit: options.lexicalLimit)
            return (ids, clock.now - started, .disk)
        }
        do {
            if let ids = try lexicalCache.lexicalChunkIDs(boardID: boardID, query: query,
                                                          limit: options.lexicalLimit) {
                return (ids, clock.now - started, .memory)
            }
            trace("board retrieval keyword index not built board=\(boardID.uuidString.prefix(8)); keyword lane off")
        } catch {
            trace("board retrieval keyword index failed board=\(boardID.uuidString.prefix(8)); keyword lane off — "
                  + error.localizedDescription)
        }
        return ([], clock.now - started, .off)
    }

    struct SemanticLane: Sendable {
        var hits: [(id: Int64, similarity: Float)] = []
        var embed: Duration = .zero
        var vectors: Duration = .zero
        var scan: Duration = .zero
        var count = 0
    }

    /// The query's vector, within `options.embedBudget`; anything wrong gives nil and the lexical
    /// lane answers alone.
    private func queryVector(_ query: String, options: BoardRetrievalOptions,
                             clock: ContinuousClock) async -> (vector: [Float]?, time: Duration) {
        guard embedder.isReady else {
            // Never load a model on the voice path.
            let embedder = self.embedder
            Task.detached(priority: .utility) { embedder.prepare() }
            return (nil, .zero)
        }
        let mark = clock.now
        let vector = await embedder.queryVector(for: query, within: options.embedBudget)
        return (vector, clock.now - mark)
    }

    /// The semantic lane for one board. An unreadable vector table leaves the lexical lane to
    /// answer alone.
    private func semantic(boardID: UUID, vector: [Float]?, options: BoardRetrievalOptions,
                          clock: ContinuousClock) -> SemanticLane {
        var lane = SemanticLane()
        guard let vector else { return lane }
        do {
            let revision = embedder.revision
            var mark = clock.now
            let matrix = try cache.matrix(boardID: boardID, revision: revision) {
                try store.boardChunkVectors(boardID: boardID, revision: revision)
            }
            lane.vectors = clock.now - mark
            lane.count = matrix.ids.count
            guard matrix.dimension == vector.count else { return lane }
            mark = clock.now
            lane.hits = BoardVectorMath.nearest(vector, in: matrix, k: options.semanticLimit,
                                                minimum: options.minimumSimilarity)
            lane.scan = clock.now - mark
            return lane
        } catch {
            trace("board retrieval semantic lane unavailable — \(error.localizedDescription)")
            return lane
        }
    }
}

public struct ScopedBoardRetriever: BoardRetrieving {
    public let retriever: BoardRetriever
    public let boardID: UUID

    public init(retriever: BoardRetriever, boardID: UUID) {
        self.retriever = retriever
        self.boardID = boardID
    }

    public func retrieve(query: String) async throws -> [BoardPassage] {
        try await retriever.retrieve(boardID: boardID, query: query)
    }

    public func recall(query: String) async throws -> [BoardPassage] {
        try await retriever.recall(boardID: boardID, query: query)
    }

    public func files(for passages: [BoardPassage]) async -> [BoardFile] {
        BoardFileLoader(store: retriever.store, boardID: boardID).files(for: passages)
    }

    public func reload(_ files: [BoardFile]) async -> [String: BoardFile?] {
        let loader = BoardFileLoader(store: retriever.store, boardID: boardID)
        var reloaded: [String: BoardFile?] = [:]
        for file in files { reloaded[file.sourceID] = .some(loader.reload(file)) }
        return reloaded
    }
}

// MARK: - Sources from existing board material

/// Never OpenUI component syntax.
public enum BoardIslandText {
    public static let maxCharacters = 8_000

    public static func source(boardID: UUID, islandID: String, title: String,
                              units: [LookupUnit], recordedAt: Date = Date()) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: boardID, sourceID: "island:\(islandID)", kind: .island,
                             provenance: "island:\(islandID)", title: title,
                             text: render(title: title, units: units), recordedAt: recordedAt)
    }

    public static func render(title: String, units: [LookupUnit]) -> String {
        var paragraphs: [String] = []
        for unit in units {
            var lines: [String] = []
            let heading = unit.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = unit.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !heading.isEmpty, !body.isEmpty { lines.append("\(heading): \(body)") }
            else if !heading.isEmpty { lines.append(heading) }
            else if !body.isEmpty { lines.append(body) }
            lines += unit.items.map { "- \($0)" }
            if !unit.columns.isEmpty { lines.append(unit.columns.joined(separator: " | ")) }
            lines += unit.rows.map { $0.joined(separator: " | ") }
            if !lines.isEmpty { paragraphs.append(lines.joined(separator: "\n")) }
        }
        let text = paragraphs.isEmpty ? title : paragraphs.joined(separator: "\n\n")
        return String(text.prefix(maxCharacters))
    }
}
