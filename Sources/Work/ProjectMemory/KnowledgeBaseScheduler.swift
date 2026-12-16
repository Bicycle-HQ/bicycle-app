import Base
import Runtime
import KnowledgeBase
import TelemetryKit
import Foundation

/// Scheduling only (git settle, debounce, Talk hold, base snapshot, run-locks, generations, cancel);
/// the run is in `KnowledgeBaseOneRun.swift`, overlays in `RepoOverlay.swift`.
public final class KnowledgeBaseScheduler: @unchecked Sendable {
    /// Nothing writes it; `KnowledgeBaseCleanup` deletes it.
    public static let stateFileName = "repo-map.json"
    /// Older boards may still carry this on an L1.
    public static let producedBy = "board memory rewritten from module notes"

    /// Used by tests that pass no `knowledgeBasePlan`.
    let plan: @Sendable (UUID) async -> ArchivistPlan?
    let archivist: Archivist
    let onProgress: @Sendable (UUID, String?) -> Void
    let onIssue: (@Sendable (String) -> Void)?
    /// The one run writes L1 after the board's first L1, so its save waits while this is true.
    let l1Pending: @Sendable (UUID) -> Bool
    /// After this the save goes on anyway.
    let l1WaitLimit: TimeInterval
    let trace: @Sendable (String) -> Void
    let knowledgeBaseLog: KnowledgeBaseLog
    let settle: @Sendable (String, Date) -> GitSettle.State
    let now: @Sendable () -> Date
    let after: @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void
    /// Base refreshes wait while Talk is open and run on `talkClosed(repoID:)`.
    let isTalkOpen: @Sendable (String) -> Bool
    let baseRunInterval: TimeInterval
    /// False defers the run with `refresh.deferred(agent.unavailable)`; nothing falls back.
    let agentAvailable: @Sendable (HarnessID) async -> Bool
    /// Nil leaves the graph out.
    let codeGraph: RepoCodeGraphUpdate?
    /// Nil falls back to `plan` (tests).
    let knowledgeBasePlan: (@Sendable (UUID) async -> KnowledgeBasePlan?)?
    /// Nil gives the top folder only.
    let buildTargets: KnowledgeBaseBuildTargets?
    let kbRunner: KnowledgeBaseRunning
    let runGate: KnowledgeBaseRunGate
    let agentRetryInterval: TimeInterval
    var agentWaits: Set<UUID> = []
    /// Nil gives no linked files.
    let neighbourQuery: KnowledgeBaseNeighbours?
    let overlayRunInterval: TimeInterval
    var overlayTimers: Set<UUID> = []
    public static let defaultOverlayRunInterval: TimeInterval = 10 * 60

    public static let defaultBaseRunInterval: TimeInterval = 30 * 60

    var repos: URL { archivist.reposDirectory }

    // Run-lock state is keyed by the repository's base owner ID, not the board.
    let lock = NSLock()
    private var running: Set<UUID> = []
    /// The strongest trigger is kept, so a queued rebuild still runs full.
    private var again: [UUID: (request: Request, trigger: String)] = [:]
    /// Keyed by overlay owner, with the request a refresh made while one was out.
    var overlayRunning: Set<UUID> = []
    var overlayAgain: [UUID: Request] = [:]
    var boardOverlays: [UUID: UUID] = [:]
    /// Pending from the call itself, before the folder is resolved, until the run starts or is skipped.
    var overlayRequested: Set<UUID> = []
    var boardFolders: [UUID: String] = [:]
    private var deferred: [UUID: Deferred] = [:]
    /// While onboarding or a guide tour runs, requests wait here, merged into the widest one asked for.
    private var held = false
    private var heldRuns: [UUID: HeldRun] = [:]
    private var debounced: [UUID: Deferred] = [:]
    private var debounceTimers: Set<UUID> = []
    var subscribers: [UUID: Set<UUID>] = [:]
    private var boardOwners: [UUID: UUID] = [:]
    /// The board whose L1 the owner's current run rewrites.
    private var summaryBoards: [UUID: UUID] = [:]
    private var overviewChecked: Set<UUID> = []
    private var folderRepos: [String: (repoID: String, owner: UUID)] = [:]
    /// Bumped when the last board on a repository is cleared or deleted; a run writes only under its starting generation.
    private var generations: [UUID: Int] = [:]
    private var tokens: [UUID: [ObjectIdentifier: ProcessRunner.CancelToken]] = [:]
    /// Held while a run checks its generation and writes, so `cancel` returns only after an in-progress write lands.
    private let writeLock = NSLock()
    let inFlight = DispatchGroup()

    /// - Parameters:
    ///   - l1Pending: the run's save waits for the board's first L1, at most `l1WaitLimit` seconds.
    public init(plan: @escaping @Sendable (UUID) async -> ArchivistPlan?,
                archivist: Archivist,
                onProgress: @escaping @Sendable (UUID, String?) -> Void = { _, _ in },
                onIssue: (@Sendable (String) -> Void)? = nil,
                l1Pending: @escaping @Sendable (UUID) -> Bool = { _ in false },
                l1WaitLimit: TimeInterval = 1_500,
                knowledgeBaseLog: KnowledgeBaseLog = KnowledgeBaseLog(),
                settle: @escaping @Sendable (String, Date) -> GitSettle.State = { path, now in
                    GitSettle.state(worktree: URL(fileURLWithPath: path).standardizedFileURL, now: now)
                },
                now: @escaping @Sendable () -> Date = Date.init,
                after: @escaping @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void = { delay, body in
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0, delay), execute: body)
                },
                isTalkOpen: @escaping @Sendable (String) -> Bool = { _ in false },
                baseRunInterval: TimeInterval = KnowledgeBaseScheduler.defaultBaseRunInterval,
                agentAvailable: @escaping @Sendable (HarnessID) async -> Bool = { _ in true },
                codeGraph: RepoCodeGraphUpdate? = nil,
                knowledgeBasePlan: (@Sendable (UUID) async -> KnowledgeBasePlan?)? = nil,
                buildTargets: KnowledgeBaseBuildTargets? = nil,
                kbRunner: @escaping KnowledgeBaseRunning = KnowledgeBaseRunner.run,
                runGate: KnowledgeBaseRunGate = .shared,
                agentRetryInterval: TimeInterval = KnowledgeBaseScheduler.defaultAgentRetryInterval,
                neighbours: KnowledgeBaseNeighbours? = nil,
                overlayRunInterval: TimeInterval = KnowledgeBaseScheduler.defaultOverlayRunInterval,
                trace: @escaping @Sendable (String) -> Void = Archivist.emit) {
        self.agentAvailable = agentAvailable
        self.codeGraph = codeGraph
        self.knowledgeBasePlan = knowledgeBasePlan
        self.buildTargets = buildTargets
        self.kbRunner = kbRunner
        self.runGate = runGate
        self.agentRetryInterval = agentRetryInterval
        self.neighbourQuery = neighbours
        self.overlayRunInterval = overlayRunInterval
        self.isTalkOpen = isTalkOpen
        self.baseRunInterval = baseRunInterval
        self.knowledgeBaseLog = knowledgeBaseLog
        self.settle = settle
        self.now = now
        self.after = after
        self.plan = plan
        self.archivist = archivist
        self.onProgress = onProgress
        self.onIssue = onIssue
        self.l1Pending = l1Pending
        self.l1WaitLimit = l1WaitLimit
        self.trace = trace
    }

    // MARK: - Starting and stopping

    /// Returns at once. A board on a repository whose base run is out joins that run.
    public func build(boardID: UUID, repoPath: String) {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if deferIfHeld(boardID: boardID, HeldRun(repoPath: repoPath, build: true, onlyIfHeadMoved: false)) {
            return
        }
        requestOverlay(boardID)
        let owner = subscribe(boardID: boardID, repoPath: repoPath).owner
        start(owner: owner, request: Request(boardID: boardID, repoPath: repoPath), trigger: "board.created",
              joinIfRunning: true)
        // A base run that is out runs the board's overlay when it ends.
        if !isRunning(owner) { startOverlay(boardID: boardID, repoPath: repoPath, trigger: "board.created") }
    }

    /// Returns at once. With `onlyIfHeadMoved` (board open), a saved base at the current `baseCommit` is left alone.
    /// A base that has run refreshes at most once per `baseRunInterval`, and not while Talk is open.
    public func refresh(boardID: UUID, repoPath: String, onlyIfHeadMoved: Bool = false) {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        if deferIfHeld(boardID: boardID,
                       HeldRun(repoPath: repoPath, build: false, onlyIfHeadMoved: onlyIfHeadMoved)) {
            return
        }
        requestOverlay(boardID)
        inFlight.enter()
        Self.io.async { [self] in
            let (repoID, owner) = subscribe(boardID: boardID, repoPath: repoPath)
            // The overlay runs after the base: at once, unless a base run is out, which runs it when it ends.
            defer {
                if !isRunning(owner) {
                    startOverlay(boardID: boardID, repoPath: repoPath,
                                 trigger: onlyIfHeadMoved ? "board.opened" : "head.moved")
                }
                inFlight.leave()
            }
            let request = Request(boardID: boardID, repoPath: repoPath)
            if deferUntilSettled(owner: owner, repoID: repoID, request: request, onlyIfHeadMoved: onlyIfHeadMoved) {
                return
            }
            if markAgainIfRunning(owner: owner, request: request,
                                  trigger: onlyIfHeadMoved ? "board.opened" : "head.moved") { return }
            // The first build of a repository is not debounced.
            guard let state = loadKBState(owner: owner) else {
                start(owner: owner, request: request, trigger: onlyIfHeadMoved ? "board.opened" : "head.moved")
                return
            }
            // A run that failed, stopped or never saved runs again on open even when HEAD cannot tell.
            if onlyIfHeadMoved, state.failed == nil, !state.pending {
                let identity = RepoIdentity.resolve(folder: repoPath)
                if identity.isGit {
                    if Self.commit(of: identity) == state.head { return }
                } else {
                    // No commit to compare: the folder's digest against the last complete run's.
                    let digest = KnowledgeBaseState.folderDigest(repoPath: repoPath)
                    let changed = digest != state.folderDigest
                    trace("[canvas memory] board open (not git) changed=\(changed) "
                          + "recorded=\(state.folderDigest != nil) folder=\(repoPath)")
                    if !changed { return }
                }
            }
            if debounce(owner: owner, repoID: repoID, request: request, onlyIfHeadMoved: onlyIfHeadMoved) { return }
            start(owner: owner, request: request, trigger: onlyIfHeadMoved ? "board.opened" : "head.moved")
        }
    }

    public func talkClosed(repoID: String) {
        let owner = RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: repos)
        lock.lock()
        let pending = debounced.removeValue(forKey: owner)
        lock.unlock()
        guard let pending else { return }
        refresh(boardID: pending.boardID, repoPath: pending.repoPath, onlyIfHeadMoved: pending.onlyIfHeadMoved)
    }

    /// The base is the repository's: its run goes on, and its documents, state and summary stay.
    public func unsubscribe(boardID: UUID) {
        lock.lock()
        guard let owner = boardOwners.removeValue(forKey: boardID) else {
            overlayRequested.remove(boardID)
            lock.unlock()
            return
        }
        subscribers[owner]?.remove(boardID)
        if subscribers[owner]?.isEmpty == true { subscribers[owner] = nil }
        boardFolders[boardID] = nil
        overlayRequested.remove(boardID)
        let overlay = boardOverlays.removeValue(forKey: boardID)
        let overlayShared = overlay.map { o in boardOverlays.values.contains(o) } ?? true
        lock.unlock()
        if let overlay, !overlayShared { cancelOwner(overlay) }
        trace("[canvas memory] kb board=\(boardID.uuidString) unsubscribed owner=\(owner.uuidString)")
    }

    /// Clears the run state (`repo.json` stays), then one full run; documents are replaced when it saves.
    public func rebuild(boardID: UUID, repoPath: String) {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        inFlight.enter()
        Self.io.async { [self] in
            defer { inFlight.leave() }
            let owner = subscribe(boardID: boardID, repoPath: repoPath).owner
            cancelOwner(owner)
            // The documents stay until the full run replaces them, so Talk keeps answering meanwhile.
            try? FileManager.default.removeItem(at: kbStateURL(owner: owner))
            trace("[canvas memory] kb owner=\(owner.uuidString) rebuild: state cleared, full run")
            start(owner: owner, request: Request(boardID: boardID, repoPath: repoPath), trigger: "rebuild")
        }
    }

    /// Unlike `rebuild`, the run state stays, so a run that is out finishes first.
    public func rewriteOverview(boardID: UUID, repoPath: String) {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        inFlight.enter()
        Self.io.async { [self] in
            defer { inFlight.leave() }
            let owner = subscribe(boardID: boardID, repoPath: repoPath).owner
            trace("[canvas memory] kb owner=\(owner.uuidString) rewrite: full run")
            start(owner: owner, request: Request(boardID: boardID, repoPath: repoPath), trigger: "rewrite")
        }
    }

    private struct HeldRun {
        var repoPath: String
        var build: Bool
        var onlyIfHeadMoved: Bool

        /// A build beats a refresh; a full refresh beats one that runs only when HEAD moved.
        func merged(with later: HeldRun) -> HeldRun {
            HeldRun(repoPath: later.repoPath, build: build || later.build,
                    onlyIfHeadMoved: onlyIfHeadMoved && later.onlyIfHeadMoved)
        }
    }

    /// On an 8 GB Mac a launch run competed with onboarding and the guide tour for memory.
    /// Runs already out are left alone; releasing starts each held request once.
    public func setHeld(_ hold: Bool) {
        lock.lock()
        guard held != hold else { lock.unlock(); return }
        held = hold
        let resumed = hold ? [:] : heldRuns
        if !hold { heldRuns = [:] }
        lock.unlock()
        for (boardID, run) in resumed {
            trace("[canvas memory] kb run resumed after tour board=\(boardID.uuidString) "
                  + "build=\(run.build) onlyIfHeadMoved=\(run.onlyIfHeadMoved)")
            if run.build {
                build(boardID: boardID, repoPath: run.repoPath)
            } else {
                refresh(boardID: boardID, repoPath: run.repoPath, onlyIfHeadMoved: run.onlyIfHeadMoved)
            }
        }
    }

    private func deferIfHeld(boardID: UUID, _ run: HeldRun) -> Bool {
        lock.lock()
        guard held else { lock.unlock(); return false }
        let merged = heldRuns[boardID].map { $0.merged(with: run) } ?? run
        heldRuns[boardID] = merged
        lock.unlock()
        trace("[canvas memory] kb run deferred: onboarding/tour board=\(boardID.uuidString) "
              + "build=\(merged.build) onlyIfHeadMoved=\(merged.onlyIfHeadMoved)")
        return true
    }

    /// When it was the last board on the repository, the run stops and nothing it started writes afterwards.
    /// The base's documents and state are never deleted here.
    public func cancel(boardID: UUID) {
        lock.lock()
        heldRuns[boardID] = nil
        guard let owner = boardOwners.removeValue(forKey: boardID) else { lock.unlock(); return }
        subscribers[owner]?.remove(boardID)
        let remaining = subscribers[owner]?.count ?? 0
        if remaining == 0 { subscribers[owner] = nil }
        boardFolders[boardID] = nil
        overlayRequested.remove(boardID)
        let overlay = boardOverlays.removeValue(forKey: boardID)
        let overlayShared = overlay.map { o in boardOverlays.values.contains(o) } ?? true
        lock.unlock()
        // The board's overlay stops with its last board; its notes stay (§5).
        if let overlay, !overlayShared { cancelOwner(overlay) }
        guard remaining == 0 else {
            trace("[canvas memory] kb board=\(boardID.uuidString) unsubscribed owner=\(owner.uuidString) "
                  + "boards=\(remaining)")
            return
        }
        cancelOwner(owner)
    }

    private func cancelOwner(_ owner: UUID) {
        writeLock.lock()
        lock.lock()
        overlayAgain[owner] = nil
        generations[owner, default: 0] += 1
        again[owner] = nil
        deferred[owner] = nil
        debounced[owner] = nil
        let live = Array((tokens.removeValue(forKey: owner) ?? [:]).values)
        lock.unlock()
        writeLock.unlock()
        live.forEach { $0.cancel() }
        trace("[canvas memory] kb owner=\(owner.uuidString) cancelled processes=\(live.count)")
    }

    /// For tests.
    public func cancelAll() {
        lock.lock()
        let owners = running.union(tokens.keys)
        lock.unlock()
        owners.forEach { cancelOwner($0) }
    }

    /// For tests.
    public func drain(timeout: TimeInterval) -> Bool {
        inFlight.wait(timeout: .now() + max(0, timeout)) == .success
    }

    struct Request: Sendable {
        var boardID: UUID
        var repoPath: String
    }

    private struct Deferred {
        var boardID: UUID
        var repoPath: String
        var onlyIfHeadMoved: Bool
    }

    @discardableResult
    private func subscribe(boardID: UUID, repoPath: String) -> (repoID: String, owner: UUID) {
        let key = RepoIdentity.folderKey(repoPath)
        lock.lock()
        let cached = folderRepos[key]
        lock.unlock()
        let resolved = cached ?? {
            let repoID = RepoIdentity.resolve(folder: repoPath).repoID
            return (repoID, RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: repos))
        }()
        lock.lock()
        folderRepos[key] = resolved
        boardFolders[boardID] = repoPath
        if let old = boardOwners[boardID], old != resolved.owner { subscribers[old]?.remove(boardID) }
        boardOwners[boardID] = resolved.owner
        subscribers[resolved.owner, default: []].insert(boardID)
        let firstCheck = overviewChecked.insert(boardID).inserted
        lock.unlock()
        // A board on an already-cleaned repository loses its own overview, which would shadow the base's.
        if firstCheck {
            let archivist = self.archivist
            Self.io.async {
                KnowledgeBaseCleanup.removeBoardOverviewIfCleaned(boardID: boardID, repoID: resolved.repoID,
                                                                  archivist: archivist)
            }
        }
        return resolved
    }

    func progress(_ owner: UUID, _ line: String?) {
        lock.lock()
        let boards = subscribers[owner] ?? []
        lock.unlock()
        for board in boards.sorted(by: { $0.uuidString < $1.uuidString }) { onProgress(board, line) }
    }

    private func setSummaryBoard(_ owner: UUID, _ board: UUID) {
        lock.lock(); summaryBoards[owner] = board; lock.unlock()
    }

    func summaryBoard(_ owner: UUID) -> UUID {
        lock.lock(); defer { lock.unlock() }
        return summaryBoards[owner] ?? owner
    }

    /// While git is mid-operation, or HEAD or the index moved within `GitSettle.window`, the refresh waits
    /// for one scheduled re-check. Returns true when deferred.
    private func deferUntilSettled(owner: UUID, repoID: String, request: Request, onlyIfHeadMoved: Bool) -> Bool {
        let now = self.now()
        let delay: TimeInterval
        let reason: String
        switch settle(request.repoPath, now) {
        case .settled:
            lock.lock(); deferred[owner] = nil; lock.unlock()
            return false
        case let .busy(marker):
            reason = "git.operation"
            delay = GitSettle.window
            trace("[canvas memory] kb board=\(request.boardID.uuidString) deferred: git operation (\(marker))")
        case let .moving(since):
            reason = "head.unsettled"
            delay = max(1, since.addingTimeInterval(GitSettle.window).timeIntervalSince(now))
            trace("[canvas memory] kb board=\(request.boardID.uuidString) deferred: HEAD moved "
                  + "\(Int(now.timeIntervalSince(since)))s ago")
        }
        lock.lock()
        let pending = deferred[owner]
        // A board open waits for HEAD only while every refresh it stands for was one.
        deferred[owner] = Deferred(boardID: request.boardID, repoPath: request.repoPath,
                                   onlyIfHeadMoved: (pending?.onlyIfHeadMoved ?? true) && onlyIfHeadMoved)
        lock.unlock()
        guard pending == nil else { return true }
        knowledgeBaseLog.run(repoID: repoID, boardID: request.boardID).write(.refreshDeferred(reason: reason))
        after(delay) { [self] in
            lock.lock()
            let next = deferred.removeValue(forKey: owner)
            lock.unlock()
            guard let next else { return }
            refresh(boardID: next.boardID, repoPath: next.repoPath, onlyIfHeadMoved: next.onlyIfHeadMoved)
        }
        return true
    }

    /// Returns true when deferred.
    private func debounce(owner: UUID, repoID: String, request: Request, onlyIfHeadMoved: Bool) -> Bool {
        let talk = isTalkOpen(repoID)
        var wait: TimeInterval = 0
        if !talk, let last = RepoKnowledgeBase.readRecord(repoID: repoID, in: repos)?.lastBaseRunAt {
            wait = last.addingTimeInterval(baseRunInterval).timeIntervalSince(now())
        }
        guard talk || wait > 0 else {
            lock.lock(); debounced[owner] = nil; lock.unlock()
            return false
        }
        lock.lock()
        let pending = debounced[owner]
        debounced[owner] = Deferred(boardID: request.boardID, repoPath: request.repoPath,
                                    onlyIfHeadMoved: (pending?.onlyIfHeadMoved ?? true) && onlyIfHeadMoved)
        let schedule = !talk && debounceTimers.insert(owner).inserted
        lock.unlock()
        trace("[canvas memory] kb owner=\(owner.uuidString) deferred: "
              + (talk ? "Talk is open" : "base ran \(Int(baseRunInterval - wait))s ago"))
        if pending == nil {
            knowledgeBaseLog.run(repoID: repoID, boardID: request.boardID).write(.refreshDeferred(reason: "debounce"))
        }
        if schedule {
            after(wait) { [self] in
                lock.lock()
                debounceTimers.remove(owner)
                let next = debounced.removeValue(forKey: owner)
                lock.unlock()
                guard let next else { return }
                refresh(boardID: next.boardID, repoPath: next.repoPath, onlyIfHeadMoved: next.onlyIfHeadMoved)
            }
        }
        return true
    }

    func isRunning(_ owner: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running.contains(owner)
    }

    private func markAgainIfRunning(owner: UUID, request: Request, trigger: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard running.contains(owner) else { return false }
        queueAgain(owner: owner, request: request, trigger: trigger)
        return true
    }

    /// Called under `lock`. A rebuild or rewrite outranks every other trigger, so it is never dropped.
    private func queueAgain(owner: UUID, request: Request, trigger: String) {
        let kept = again[owner].map { Self.isForcing($0.trigger) && !Self.isForcing(trigger) ? $0.trigger : trigger }
        again[owner] = (request, kept ?? trigger)
    }

    static func isForcing(_ trigger: String) -> Bool { trigger == "rebuild" || trigger == "rewrite" }

    /// With `joinIfRunning`, the board only subscribes: the run that is out serves it.
    func start(owner: UUID, request: Request, trigger: String, joinIfRunning: Bool = false) {
        lock.lock()
        if running.contains(owner) {
            if !joinIfRunning { queueAgain(owner: owner, request: request, trigger: trigger) }
            lock.unlock()
            return
        }
        running.insert(owner)
        inFlight.enter()
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            var request = request
            var trigger = trigger
            while true {
                let last = await run(owner: owner, request: request, trigger: trigger)
                if let next = takeAgain(owner: owner) {
                    request = next.request
                    trigger = next.trigger
                    continue
                }
                // A run stopped at the plan limit leaves its line until the next run replaces it.
                progress(owner, last)
                overlaysAfterBase(owner)
                inFlight.leave()
                return
            }
        }
    }

    private func takeAgain(owner: UUID) -> (request: Request, trigger: String)? {
        lock.lock(); defer { lock.unlock() }
        if let next = again.removeValue(forKey: owner) { return next }
        running.remove(owner)
        return nil
    }

    func generation(_ owner: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return generations[owner, default: 0]
    }

    /// Runs `write` only while `generation` is the owner's current one.
    @discardableResult
    func whileCurrent(_ owner: UUID, _ generation: Int, _ write: () -> Void) -> Bool {
        writeLock.lock(); defer { writeLock.unlock() }
        guard self.generation(owner) == generation else { return false }
        write()
        return true
    }

    /// Nil when the owner was cancelled.
    func token(boardID owner: UUID, generation: Int) -> ProcessRunner.CancelToken? {
        lock.lock(); defer { lock.unlock() }
        guard generations[owner, default: 0] == generation else { return nil }
        let token = ProcessRunner.CancelToken()
        tokens[owner, default: [:]][ObjectIdentifier(token)] = token
        return token
    }

    func release(_ token: ProcessRunner.CancelToken, boardID owner: UUID) {
        lock.lock(); defer { lock.unlock() }
        tokens[owner]?[ObjectIdentifier(token)] = nil
    }

    // MARK: - The base

    struct BaseTarget: Sendable {
        enum Source: String, Sendable {
            /// A user worktree on `baseCommit` with no tracked change, borrowed as it is.
            case cleanWorktree = "clean-worktree"
            case snapshot
            case folder = "folder (not git)"
        }

        let identity: RepoIdentity
        /// The borrowed clean worktree or the app's snapshot at `baseCommit`, or the folder itself when it is not a git repository.
        let root: String
        let baseCommit: String?
        var source: Source = .folder

        var traceText: String {
            switch source {
            case .folder: return "source=folder (not git) path=\(root)"
            case .cleanWorktree, .snapshot:
                return "source=\(source.rawValue) path=\(root) commit=\(baseCommit ?? "none")"
            }
        }
    }

    static func baseCommit(repoPath: String) -> String? {
        let identity = RepoIdentity.resolve(folder: repoPath)
        guard identity.isGit else { return nil }
        return commit(of: identity)
    }

    static func commit(of identity: RepoIdentity) -> String? {
        let ref = identity.defaultBranchRef ?? "HEAD"
        let result = Shell.run(Shell.git, ["--git-dir=\(identity.repoKey)", "rev-parse", "--verify", "-q",
                                                 "\(ref)^{commit}"])
        let commit = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return result.status == 0 && !commit.isEmpty ? commit : nil
    }

    /// A worktree whose HEAD is `baseCommit` with no uncommitted change to tracked files.
    static func cleanWorktree(repoPath: String, at commit: String) -> String? {
        let list = Shell.run(Shell.git, ["-C", repoPath, "worktree", "list", "--porcelain"])
        guard list.status == 0 else { return nil }
        var candidates: [(path: String, head: String?)] = []
        for line in String(decoding: list.stdout, as: UTF8.self).components(separatedBy: "\n") {
            if line.hasPrefix("worktree ") {
                candidates.append((String(line.dropFirst("worktree ".count)), nil))
            } else if line.hasPrefix("HEAD "), !candidates.isEmpty {
                candidates[candidates.count - 1].head = String(line.dropFirst("HEAD ".count))
            }
        }
        let asked = RepoIdentity.folderKey(repoPath)
        candidates.sort { a, b in RepoIdentity.folderKey(a.path) == asked && RepoIdentity.folderKey(b.path) != asked }
        for candidate in candidates where candidate.head == commit {
            guard FileManager.default.fileExists(atPath: candidate.path) else { continue }
            let status = Shell.run(Shell.git, ["-C", candidate.path, "status", "--porcelain",
                                                     "--untracked-files=no"])
            if status.status == 0, status.stdout.isEmpty { return candidate.path }
        }
        return nil
    }

    /// The base never sees uncommitted edits. Deferred only when the default branch has no commit,
    /// or the snapshot could not be written.
    func baseTarget(repoPath: String) -> Result<BaseTarget, BaseDeferral> {
        let identity = RepoIdentity.resolve(folder: repoPath)
        guard identity.isGit else {
            return .success(BaseTarget(identity: identity, root: repoPath, baseCommit: nil, source: .folder))
        }
        guard let commit = Self.commit(of: identity) else {
            return .failure(BaseDeferral(reason: "no.baseCommit", identity: identity))
        }
        if let worktree = Self.cleanWorktree(repoPath: repoPath, at: commit) {
            return .success(BaseTarget(identity: identity, root: worktree, baseCommit: commit,
                                       source: .cleanWorktree))
        }
        let snapshot = Self.baseSnapshotURL(repoID: identity.repoID, repos: repos).path
        guard Self.prepareBaseSnapshot(at: snapshot, commonDir: identity.repoKey, commit: commit) else {
            return .failure(BaseDeferral(reason: "baseSnapshot.failed", identity: identity))
        }
        return .success(BaseTarget(identity: identity, root: snapshot, baseCommit: commit, source: .snapshot))
    }

    static func baseSnapshotURL(repoID: String, repos: URL) -> URL {
        RepoKnowledgeBase.repoDirectory(repoID: repoID, in: repos)
            .appendingPathComponent("base-snapshot", isDirectory: true)
    }

    /// The snapshot is its own git repo borrowing objects via `objects/info/alternates`, not a user worktree,
    /// so the user's index, branches and refs are never touched. LFS files stay pointers; no hook runs.
    static func prepareBaseSnapshot(at path: String, commonDir: String, commit: String) -> Bool {
        let manager = FileManager.default
        let dotGit = (path as NSString).appendingPathComponent(".git")
        let git = Shell.git
        let quiet = ["-c", "core.hooksPath=/dev/null", "-C", path]
        if !manager.fileExists(atPath: (dotGit as NSString).appendingPathComponent("HEAD")) {
            try? manager.removeItem(atPath: path)
            do { try manager.createDirectory(atPath: path, withIntermediateDirectories: true) } catch { return false }
            guard Shell.run(git, quiet + ["init", "-q"]).status == 0,
                  Shell.run(git, quiet + ["config", "gc.auto", "0"]).status == 0 else { return false }
        }
        let alternates = URL(fileURLWithPath: dotGit).appendingPathComponent("objects/info/alternates")
        let objects = (commonDir as NSString).appendingPathComponent("objects") + "\n"
        if (try? String(contentsOf: alternates, encoding: .utf8)) != objects {
            do {
                try manager.createDirectory(at: alternates.deletingLastPathComponent(), withIntermediateDirectories: true)
                try objects.write(to: alternates, atomically: true, encoding: .utf8)
            } catch { return false }
        }
        let environment = ["GIT_LFS_SKIP_SMUDGE": "1"]
        guard Shell.run(git, quiet + ["update-ref", "--no-deref", "HEAD", commit]).status == 0,
              Shell.run(git, quiet + ["reset", "-q", "--hard", commit], environment: environment).status == 0,
              Shell.run(git, quiet + ["clean", "-ffdxq"]).status == 0 else { return false }
        let head = Shell.run(git, quiet + ["rev-parse", "HEAD"])
        return head.status == 0
            && String(decoding: head.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == commit
    }

    struct BaseDeferral: Error {
        let reason: String
        let identity: RepoIdentity
    }

    /// Git and file reads block, so they run here, off the cooperative pool.
    static let io = DispatchQueue(label: "canvas.repo-map.io", qos: .utility, attributes: .concurrent)

    /// Waits without holding a thread of the cooperative pool.
    func offPool<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            Self.io.async { continuation.resume(returning: body()) }
        }
    }

    // MARK: - One run

    final class RunLog: @unchecked Sendable {
        let run: KnowledgeBaseLog.Run
        private let lock = NSLock()
        private var storedTotals = KnowledgeBaseTotals()
        private var started = false

        init(_ run: KnowledgeBaseLog.Run) { self.run = run }

        /// `scope` is `full`, `patch` or `overlay`; `mode` is the run mode.
        func start(trigger: String, scope: String, mode: String, producer: KnowledgeBaseProducer) {
            lock.lock()
            started = true
            lock.unlock()
            run.write(.runStart(trigger: trigger, scope: scope, mode: mode, producer: producer))
        }

        func update(_ change: (inout KnowledgeBaseTotals) -> Void) { lock.lock(); change(&storedTotals); lock.unlock() }

        func agentRunEnd(scope: String, mode: String, outcome: String, result: KnowledgeBaseRunResult) {
            let stats = result.stats
            run.write(.agentRunEnd(KnowledgeBaseAgentRun(
                scope: scope, mode: mode, harness: stats.harness, outcome: outcome, turns: stats.turns,
                durationMs: Int(stats.seconds * 1_000), tokens: stats.tokens, costUSD: stats.costUSD,
                subsystems: result.answer?.subsystems.count ?? 0, flows: result.answer?.flows.count ?? 0,
                bytes: stats.answerBytes, repaired: stats.repaired)))
        }

        func end(durationMs: Int, stopped: String?) {
            lock.lock()
            guard started else { lock.unlock(); return }
            var totals = storedTotals
            lock.unlock()
            totals.durationMs = durationMs
            if totals.stopped == nil { totals.stopped = stopped }
            run.write(.runEnd(totals: totals))
        }
    }

    /// With no commit on the default branch the run is deferred to the next trigger.
    private func run(owner: UUID, request: Request, trigger: String) async -> String? {
        let started = Date()
        let generation = self.generation(owner)
        Trace.line("kb run begin owner=\(owner.uuidString) trigger=\(trigger)")
        let found: Result<BaseTarget, BaseDeferral> = await offPool { [self] in baseTarget(repoPath: request.repoPath) }
        let targetMs = Int(Date().timeIntervalSince(started) * 1_000)
        switch found {
        case let .success(value):
            Trace.line("kb step base_target owner=\(owner.uuidString) source=\(value.source) ms=\(targetMs)")
        case let .failure(deferral):
            Trace.line("kb step base_target owner=\(owner.uuidString) failed=\(deferral.reason) ms=\(targetMs)")
        }
        let target: BaseTarget
        switch found {
        case let .failure(deferral):
            let why = deferral.reason == "no.baseCommit"
                ? "the default branch (\(deferral.identity.defaultBranchRef ?? "HEAD")) has no commit"
                : "the snapshot of the default branch could not be written"
            trace("[canvas memory] kb owner=\(owner.uuidString) deferred: \(why) "
                  + "reason=\(deferral.reason) folder=\(request.repoPath)")
            knowledgeBaseLog.run(repoID: deferral.identity.repoID, boardID: request.boardID)
                .write(.refreshDeferred(reason: deferral.reason))
            return nil
        case let .success(value): target = value
        }
        trace("[canvas memory] kb owner=\(owner.uuidString) base \(target.traceText) folder=\(request.repoPath)")
        setSummaryBoard(owner, request.boardID)
        let log = RunLog(knowledgeBaseLog.run(repoID: target.identity.repoID, boardID: request.boardID))
        let line = await oneRun(owner: owner, request: request, target: target, trigger: trigger, log: log)
        let stopped: String? = self.generation(owner) != generation ? "cancelled" : nil
        log.end(durationMs: Int(Date().timeIntervalSince(started) * 1_000), stopped: stopped)
        return line
    }

    /// Nil is the line it leaves.
    @discardableResult
    func cancelled(_ board: String) -> String? {
        trace("[canvas memory] kb board=\(board) stopped: the board was cleared or deleted")
        return nil
    }

    // MARK: - State

    static func head(repoPath: String) -> String? {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        guard let output = ProjectDocuments.git(["rev-parse", "HEAD"], root: root)?.first else { return nil }
        let head = output.trimmingCharacters(in: .whitespacesAndNewlines)
        return head.isEmpty ? nil : head
    }
}
