import Base
import Runtime
import KnowledgeBase
import TelemetryKit
import Foundation
import Observation
import VoiceTurn

/// Weak box so `FactStorePass.onIssue` can be built before `self` is initialized.
/// `@unchecked Sendable`: `manager` is written once on the main actor before any read.
private final class FactIssueRelay: @unchecked Sendable {
    weak var manager: SessionManager?
}

/// Off-main readable copies for the repository map.
final class TalkRepos: @unchecked Sendable {
    static let queue = DispatchQueue(label: "canvas.talk-repos")
    private let lock = NSLock()
    private var open: [String: Int] = [:]
    func contains(_ repoID: String) -> Bool { lock.lock(); defer { lock.unlock() }; return (open[repoID] ?? 0) > 0 }
    func insert(_ repoID: String) { lock.lock(); open[repoID, default: 0] += 1; lock.unlock() }
    /// True when Talk is closed on the repository after the removal.
    func remove(_ repoID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let count = max(0, (open[repoID] ?? 0) - 1)
        open[repoID] = count == 0 ? nil : count
        return count == 0
    }
}

/// Each board's folder, read off the main actor.
public final class BoardFolderIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [UUID: String] = [:]
    public init() {}
    public func folder(_ boardID: UUID) -> String? { lock.lock(); defer { lock.unlock() }; return folders[boardID] }
    func set(_ boards: [Board]) {
        let map = Dictionary(boards.map { ($0.id, $0.cwd) }, uniquingKeysWith: { first, _ in first })
        lock.lock(); folders = map; lock.unlock()
    }
}

private final class LockedBoardIDs: @unchecked Sendable {
    private let lock = NSLock()
    private var ids: Set<UUID> = []
    func insert(_ id: UUID) { lock.lock(); ids.insert(id); lock.unlock() }
    func remove(_ id: UUID) { lock.lock(); ids.remove(id); lock.unlock() }
    func contains(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return ids.contains(id) }
}

@MainActor
@Observable
public final class SessionManager {
    public internal(set) var boards: [Board] = [] {
        didSet { boardFolders.set(boards) }
    }
    @ObservationIgnored public nonisolated let boardFolders = BoardFolderIndex()
    @ObservationIgnored nonisolated let talkRepos = TalkRepos()
    let boardStore: BoardStore

    /// Kept only to purge a deleted board's cards.
    private let outcomeStore: OutcomeStore

    /// `CanvasCore` must not link SQLite, so the app sets this. `nil` still deletes the board and traces that history was not reached.
    public var purgeLedger: (any BoardPurgeLedger)?

    public var clearLedger: (any BoardClearLedger)?

    public var duplicateLedger: (any BoardDuplicateLedger)?

    /// Board views key their identity on this, so a clear rebuilds canvas and transcript.
    public private(set) var boardClearGeneration: [UUID: Int] = [:]

    public var onBoardMemoryCleared: ((Board) -> Void)?

    private let memoryStore: any WorkingMemoryStore

    public let archivist: Archivist?

    public let kbScheduler: KnowledgeBaseScheduler?
    let knowledgeBaseMigration: KnowledgeBaseMigrationGate
    public private(set) var kbLines: [UUID: String] = [:]

    private let workingMemoryPass: WorkingMemoryPass?
    private let boardMemoryWriter: BoardMemoryWriter?
    private let boardMemoryPlan: @Sendable (Board?) -> ArchivistPlan?
    /// The first L1 runs only on a usable agent; otherwise the knowledge base writes L1 later.
    private let agentAvailable: @Sendable (HarnessID) async -> Bool
    /// Talk waits for these boards.
    public private(set) var boardMemoryWriting: Set<UUID> = []
    /// Readable off the main actor; change only next to `boardMemoryWriting`.
    private let boardMemoryWritingIDs: LockedBoardIDs
    /// Talk waits for L2.
    public private(set) var boardIndexProgress: [UUID: BoardEmbeddingProgress] = [:]
    /// A board that existed before the index was rebuilt is never indexed.
    public var onBoardCreated: ((Board) -> Void)?
    /// For tests.
    nonisolated let seedLines = SeedLineRecorder()

    /// `nil` in tests and headless runs.
    public var canvasRegistry: (any BoardSurfaces)?

    /// `AppModel` owns `VoiceModel`, so the decision is raised, not taken here.
    public var endConversationForSession: ((String) -> Void)?

    /// A deleted or cleared board leaves no served preview running.
    public var releaseServedPreviews: (@MainActor (UUID) -> Void)?

    @ObservationIgnored package weak var iterationLoop: IterationLoop?
    @ObservationIgnored package weak var workflowRunner: WorkflowRunner?

    public var browserToolsForBoard: (@MainActor (UUID) -> BrowserToolsEndpoint?)? {
        get { lookups.browserToolsForBoard }
        set { lookups.browserToolsForBoard = newValue }
    }

    public var typedBriefTakesLookupLane: ((String, LookupVerb, AgentSession) -> Void)?

    public var typedTurn: ((String, AgentSession) -> Void)?

    public var typedTurnsAvailable: ((AgentSession) -> Bool)?

    /// Tests use a scratch domain: pane keys are global and the suite runs in parallel.
    public var paneDefaults: UserDefaults = .standard

    /// Read in `init`, so the sidebar's first body already shows the person's names.
    private let aliasStore: AliasStore
    private var sessionAliases: [String: String] = [:]

    /// `CanvasCore` must not link SQLite, so the app sets this. Without it a board keeps its name.
    public var conversationLedger: (any ConversationLedger)?

    public var boardNamer: @Sendable ([ConversationMessage]) -> String? = { BoardNamer.name(from: $0) }

    /// Per launch, not persisted. Generic names are discarded, so more than one attempt is allowed.
    private var autoNameAttempts: [UUID: Int] = [:]
    private var namingInFlight: Set<UUID> = []

    /// Each attempt is a subprocess; the first substantive turn can still produce an empty label.
    public static let maxAutoNameAttempts = 3

    /// `BoardNamer` blocks on a subprocess for up to a minute; keep it off the cooperative pool.
    private static let namingQueue = DispatchQueue(label: "com.canvas.board-naming", qos: .utility)

    public let lookups: LookupCoordinator
    public let registry: HarnessRegistry

    private let facts: any FactStoreWriting

    public let dispatchActivity = DispatchActivityMonitor()

    /// Keeps every dispatch for the life of the launch; `dispatchActivity` drops runs after five minutes.
    public let activityLedger = ActivityLedger()

    /// The goals the person's instructions belong to.
    public let boardTasks = BoardTaskStore()

    public func taskLabel(forRun run: WorkRun) -> String? {
        guard let boardID = run.scope.boardID else { return nil }
        let known = lookups.tasks.first { $0.id == run.taskID }?.boardTaskID
        let task = known.flatMap { boardTasks.task($0, boardID: boardID) }
            ?? boardTasks.task(forRun: run.id, boardID: boardID)
        let label = task?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return label.isEmpty ? nil : label
    }
    public var onNotepadOutput: (@MainActor (_ boardID: UUID, _ boardTaskID: UUID?) -> Void)?
    /// Whether a request is for slides, and its deck workspace; nil runs in the board's folder.
    public var slidesRouter: (@MainActor (SlidesRouteRequest) -> SlidesRoute?)?

    /// Board activity persists across relaunch. `AppModel` builds it: `CanvasCore` cannot name `Journal`.
    public var boardActivity: ActivityRecorder? {
        didSet { restoreBoardActivity() }
    }

    /// One broker per launch, so "allow all edits" means the run, not the app.
    public let permissions: PermissionBroker

    /// Lets a Stop event end the conversation the CLI holds open. `var` only for tests.
    public var stdinChannels: AgentStdinRegistry = .shared

    private var headlessRuns: [String: (sessionID: String, cancel: ProcessRunner.CancelToken)] = [:]

    /// Tests must not depend on the machine's own hook; production never replaces it.
    var hookStatusProbe: () -> StopHookInstaller.Status = { StopHookInstaller.status() }

    public var selectedSessionID: String? {
        didSet {
            guard selectedSessionID != oldValue else { return }
            TurnLedger.hideGeneration(on: oldValue.flatMap(UUID.init(uuidString:)), reason: "board_switched")
            Trace.line("selection changed \(oldValue ?? "nil") -> \(selectedSessionID ?? "nil")")
            if let opened = selectedSessionID.flatMap(UUID.init(uuidString:)) {
                notifications.resolve(boardID: opened)
            }
            // Trace what it shows: a board that resolves to nothing renders no Talk control.
            if let board = selectedBoard {
                Trace.line("board selected \(board.id.uuidString) -> session \(session(for: board)?.id ?? "none")")
                // A restart opens the board last open.
                paneDefaults.set(board.id.uuidString, forKey: Self.lastSelectedBoardKey)
                // Opening a board on a git folder turns Entire on.
                EntireEnabler.ensure(folder: board.cwd)
                // A board's past runs load when it opens, not at launch.
                restoreActivityIfNeeded(board.id, deferred: oldValue != nil)
                importOriginSession(board.id)
            }
            // Opening a board seeds nothing.
            onSelectionChanged?(selectedSessionID)
        }
    }

    public static let lastSelectedBoardKey = "lastSelectedBoardID"

    /// Call before the launch warm so the warm opens this board.
    public func restoreLastSelectedBoard() {
        guard selectedSessionID == nil,
              let id = paneDefaults.string(forKey: Self.lastSelectedBoardKey),
              boards.contains(where: { $0.id.uuidString == id })
        else { return }
        Trace.line("selection restored \(id) (the board last selected)")
        selectedSessionID = id
    }

    public var brief: String = ""
    public private(set) var isSending = false

    public private(set) var log: [LogEntry] = []
    /// Keyed by brief, not session: a turn already in flight would mark a new brief finished.
    private let tracker: DispatchTracker
    public let outcomes: OutcomeCoordinator

    // MARK: - Notifications

    public let notifications = NotificationStore()

    /// A finished or failed card and its board; nil means no announcement, the notification still posts.
    public var onOutcomeResolved: ((OutcomeCard, UUID?) -> Void)?

    /// Carries the new selection, `nil` when nothing is selected.
    public var onSelectionChanged: ((String?) -> Void)?

    public private(set) var hookStatus: StopHookInstaller.Status = .notInstalled
    public var hookMessage: String?

    private var watcher: StopEventWatcher?
    private var refreshTimer: Timer?

    /// Keeps the relay alive; `onIssue` captures it weakly.
    private let factIssueRelay: FactIssueRelay

    public struct LogEntry: Identifiable, Sendable {
        public enum Kind: Sendable { case sent, finished, failure, info }
        public let id = UUID()
        public let at = Date()
        public let kind: Kind
        public let title: String
        public let detail: String
        public var singleLine: Bool = false
    }

    /// Resolves through the selected board, the only thing the sidebar offers.
    public var selectedSession: AgentSession? {
        selectedBoard.flatMap { session(for: $0) }
    }

    public var canSend: Bool {
        guard let session = selectedSession, !isSending else { return false }
        guard headlessBoard(for: session) != nil else { return false }
        return !brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// With a voice model route, any board takes a typed turn, even one whose agent has exited.
    public func canSendTranscriptMessage(to session: AgentSession?) -> Bool {
        guard let session else { return false }
        if typedTurn != nil, typedTurnsAvailable?(session) == true { return true }
        return canAttachTranscriptImages(to: session)
    }

    /// The board's agent opens the file, so the session must be a board's.
    public func canAttachTranscriptImages(to session: AgentSession?) -> Bool {
        guard let session, !isSending else { return false }
        return headlessBoard(for: session) != nil
    }

    public func typedTurnSession(for board: Board) -> AgentSession {
        boardSession(board)
    }

    public init(boardStore: BoardStore = BoardStore(), outcomeStore: OutcomeStore = CanvasStore(),
                dispatchLedger: DispatchLedger? = nil, lookups: LookupCoordinator? = nil,
                aliasStore: AliasStore? = nil, permissions: PermissionBroker? = nil,
                facts: (any FactStoreWriting)? = nil,
                workingMemory: WorkingMemoryWiring? = nil,
                memoryStore: (any WorkingMemoryStore)? = nil,
                registry: HarnessRegistry = .current) {
        self.registry = registry
        self.boardStore = boardStore
        self.outcomeStore = outcomeStore
        self.permissions = permissions ?? PermissionBroker()
        // Defaulted here because a parameter default cannot see another parameter.
        self.aliasStore = aliasStore ?? AliasStore(directory: boardStore.directory)
        self.lookups = lookups ?? LookupCoordinator(registry: registry)
        self.tracker = DispatchTracker(ledger: dispatchLedger)
        // Loaded before the first body: `List(selection:)` will not select rows in a section added after first layout.
        self.boards = (try? boardStore.loadAll()) ?? []
        self.sessionAliases = (try? self.aliasStore.load()) ?? [:]
        // `onIssue` is built before `self` is initialized; the relay points at `self` afterward.
        let relay = FactIssueRelay()
        let factStore = workingMemory?.store ?? FactStore()
        let memoryStore = memoryStore ?? factStore
        self.memoryStore = memoryStore
        self.boardMemoryWriter = workingMemory.map { BoardMemoryWriter(store: memoryStore, runner: $0.boardMemoryRunner) }
        self.agentAvailable = workingMemory?.knowledgeBaseAgentAvailable ?? { @Sendable _ in true }
        if let plan = workingMemory?.boardMemoryPlan {
            self.boardMemoryPlan = plan
        } else {
            self.boardMemoryPlan = { (_: Board?) -> ArchivistPlan? in nil }
        }
        let factPass: any FactStoreWriting = facts ?? FactStorePass(
            store: factStore,
            cache: MetadataCache(),
            onIssue: { [weak relay] detail in
                // `onIssue` fires on `factQueue`, not the main actor.
                Task { @MainActor in
                    relay?.manager?.append(.failure, "Fact store issue", detail)
                }
            }
        )
        var pass: any FactStoreWriting
        var memoryPass: WorkingMemoryPass?
        if let workingMemory {
            let resolveFallback = workingMemory.resolveFallback
            let resolveRoute = workingMemory.route
            let manager = WorkingMemoryPass(
                fallback: factPass,
                store: memoryStore,
                config: workingMemory.config,
                route: { [weak relay] boardID in
                    let board = await MainActor.run { relay?.manager?.boards.first { $0.id == boardID } }
                    return await resolveRoute(board)
                },
                resolveFallback: { [weak relay] boardID in
                    let board = await MainActor.run { relay?.manager?.boards.first { $0.id == boardID } }
                    return await resolveFallback(board)
                },
                ledger: workingMemory.ledger,
                boardItems: workingMemory.boardItems,
                project: workingMemory.project,
                transcriptPath: workingMemory.transcriptPath,
                transport: workingMemory.transport,
                onIssue: { [weak relay] detail in
                    Task { @MainActor in
                        relay?.manager?.append(.failure, "Working memory", detail)
                    }
                },
                jevEndpoint: workingMemory.jevEndpoint
            )
            memoryPass = manager
            pass = manager
            Trace.line("working memory pass installed")
        } else {
            pass = factPass
        }
        self.workingMemoryPass = memoryPass
        // The archivist is on only while the RAG switch is.
        var archivist: Archivist?
        if let workingMemory, let documents = workingMemory.boardDocuments {
            let config = workingMemory.config
            // Job records run on the model picker's plan.
            let planFor = workingMemory.boardMemoryPlan
            archivist = Archivist(
                enabled: { config().retrievalEnabled },
                plan: { [weak relay] boardID in
                    await MainActor.run {
                        let board = relay?.manager?.boards.first { $0.id == boardID }
                        return planFor(board) ?? ArchivistPlan.forBoard(
                            board, effort: ArchivistPlan.effort(setting: config().knowledgeBaseEffort))
                    }
                },
                documents: documents,
                index: workingMemory.boardRetrieval,
                memory: memoryStore,
                ledger: workingMemory.ledger,
                transcriptPath: workingMemory.transcriptPath,
                runner: workingMemory.archivistRunner,
                agentAvailable: workingMemory.knowledgeBaseAgentAvailable,
                directory: workingMemory.archivistDirectory ?? SupportDirectories.boardsDirectory,
                reposDirectory: workingMemory.resolvedReposDirectory,
                onIssue: { [weak relay] detail in
                    Task { @MainActor in relay?.manager?.append(.failure, "Deep memory", detail) }
                }
            )
        }
        self.archivist = archivist
        var kbScheduler: KnowledgeBaseScheduler?
        let migrationGate = KnowledgeBaseMigrationGate()
        let boardMemoryWritingIDs = LockedBoardIDs()
        if let workingMemory, let archivist {
            let planFor = workingMemory.boardMemoryPlan
            let knowledgeBaseLog = workingMemory.resolvedKnowledgeBaseLog
            // Once per install, before any knowledge base run.
            let launchBoards = (try? boardStore.loadAll()) ?? []
            Task.detached(priority: .utility) {
                KnowledgeBaseCleanup.runOnce(boards: launchBoards, archivist: archivist)
                migrationGate.open()
            }
            let kbPlanFor = workingMemory.knowledgeBasePlan
            kbScheduler = KnowledgeBaseScheduler(
                plan: { [weak relay] boardID in
                    await MainActor.run {
                        relay?.manager?.boards.first { $0.id == boardID }.flatMap { planFor($0) }
                    }
                },
                archivist: archivist,
                onProgress: { [weak relay] boardID, line in
                    Task { @MainActor in relay?.manager?.kbProgressChanged(line, boardID: boardID) }
                },
                onIssue: { [weak relay] detail in
                    Task { @MainActor in relay?.manager?.append(.failure, "Knowledge base", detail) }
                },
                l1Pending: { boardMemoryWritingIDs.contains($0) },
                // Two attempts of up to `BoardMemoryWriter.timeout` each.
                l1WaitLimit: 2 * BoardMemoryWriter.timeout + 120,
                knowledgeBaseLog: knowledgeBaseLog,
                isTalkOpen: { [talkRepos] repoID in talkRepos.contains(repoID) },
                baseRunInterval: workingMemory.knowledgeBaseRunInterval,
                agentAvailable: workingMemory.knowledgeBaseAgentAvailable,
                codeGraph: workingMemory.codeGraph,
                knowledgeBasePlan: { [weak relay] boardID in
                    await MainActor.run {
                        kbPlanFor(relay?.manager?.boards.first { $0.id == boardID })
                    }
                },
                buildTargets: workingMemory.buildTargets,
                neighbours: workingMemory.neighbours
            )
            // On launch, after the migration, delete overlays whose worktree is gone.
            let launchFolders = launchBoards.map(\.cwd).filter { !$0.isEmpty }
            migrationGate.after { [kbScheduler] in
                var seen: Set<String> = []
                for folder in launchFolders where FileManager.default.fileExists(atPath: folder) {
                    guard seen.insert(RepoIdentity.resolve(folder: folder).repoID).inserted else { continue }
                    kbScheduler?.pruneOverlays(repoPath: folder)
                }
            }
        }
        if kbScheduler == nil { migrationGate.open() }
        if kbScheduler != nil {
            let repos = archivist?.reposDirectory ?? SupportDirectories.reposDirectory
            workingMemory?.boardRetrieval?.setKnowledgeOwners { _, folder in
                folder.map { RepoKnowledgeBase.knowledgeOwners(folder: $0, in: repos) } ?? []
            }
            // Base documents a worktree's overlay removed stay out of the board's queries.
            workingMemory?.boardRetrieval?.setHiddenSources { _, folder in
                folder.map { RepoOverlay.hiddenSourceIDs(folder: $0, in: repos) } ?? []
            }
        }
        self.kbScheduler = kbScheduler
        self.knowledgeBaseMigration = migrationGate
        self.boardMemoryWritingIDs = boardMemoryWritingIDs
        if workingMemory?.boardRetrieval != nil || archivist != nil {
            pass = JobFollowUpPass(base: pass, index: workingMemory?.boardRetrieval, archivist: archivist,
                                   kbScheduler: kbScheduler, migrationGate: migrationGate)
        }
        self.facts = pass
        let outcomes = OutcomeCoordinator(
            tracker: tracker, store: outcomeStore, facts: pass,
            boardIDForSession: { [weak relay] sessionID in
                relay?.manager.flatMap { Self.boardID(forSessionID: sessionID, in: $0.boards) }
            }
        )
        self.outcomes = outcomes
        // Required: without it `relay` deallocates and `onIssue` never fires.
        self.factIssueRelay = relay
        relay.manager = self

        // Both `handle(_:)` and `retryUnmatched()` funnel through here, so a retried correlation also gets an Activity row.
        outcomes.onCorrelated = { [weak self] _, _, card in
            self?.report(card)
        }
        // A `.ready` card posts a completion; `.failed`/`.interrupted` posts an error.
        outcomes.onResolved = { [weak self] card in
            guard let self else { return }
            let boardID = card.boardID ?? Self.boardID(forSessionID: card.sessionID, in: self.boards)
            switch card.state {
            case .ready:
                // `sessionLabel` stays the session name: the banner title names the board by it.
                self.notifications.post(sessionLabel: card.sessionName, kind: .completion,
                                        detail: CompletionAnnouncer.headline(for: card.state), boardID: boardID)
            case .failed, .interrupted:
                self.notifications.post(sessionLabel: card.sessionName, kind: .error, boardID: boardID)
            case .extracting:
                return
            }
            self.onOutcomeResolved?(card, boardID)
        }
        outcomes.trace = { Trace.line($0) }
        self.notifications.trace = { Trace.line($0) }
        self.lookups.trace = { Trace.line($0) }
        self.lookups.boardExists = { [weak self] id in self?.boards.contains { $0.id == id } ?? false }
        self.lookups.boardFolder = { [weak self] id in self?.boards.first { $0.id == id }?.cwd }
        // Each change run's range is kept with the board, for "show me the diff".
        self.lookups.boardChangeRunStarted = { [weak self] id, run in
            self?.storeChangeRun(boardID: id) { runs in
                runs.append(run)
                if runs.count > Board.changeRunLimit { runs.removeFirst(runs.count - Board.changeRunLimit) }
            }
        }
        self.lookups.boardChangeRunEnded = { [weak self] id, runID, end, commits in
            self?.storeChangeRun(boardID: id) { runs in
                guard let index = runs.lastIndex(where: { $0.runID == runID }) else { return }
                runs[index].endSHA = end
                runs[index].commits = commits
                runs[index].endedAt = Date()
            }
        }
        self.lookups.onLedgerError = { [weak self] detail in
            self?.append(.failure, "Background task not journaled", detail)
        }

        // Attached from outside: `DispatchTracker` must not know about transcripts, timers or panes.
        dispatchActivity.trace = { Trace.line($0) }
        tracker.onRecorded = { [weak self] sessionID, dispatch in
            guard let self else { return }
            // First, before any early return: a board with no resolvable transcript still has a dispatch outstanding.
            self.republishAwaiting(for: sessionID)
            if let board = self.boards.first(where: { $0.sessionID == sessionID }) {
                self.considerAutoName(board: board)
            }
            // Before the transcript guard, so a board with no transcript still gets an Activity row.
            self.activityLedger.record(sessionID: sessionID, token: dispatch.token,
                                       brief: dispatch.brief, at: dispatch.dispatchedAt)
            guard let cwd = self.cwd(forSessionID: sessionID),
                  let path = DispatchActivityMonitor.transcriptPath(sessionID: sessionID, cwd: cwd)
            else { return }
            self.dispatchActivity.start(token: dispatch.token, sessionID: sessionID,
                                        transcriptPath: path, offset: dispatch.transcriptOffset,
                                        brief: dispatch.brief)
        }
        // Every path that removes a pending entry fires this, so no feed leaks.
        tracker.onClosed = { [weak self] sessionID, token in
            guard let self else { return }
            self.republishAwaiting(for: sessionID)
            self.dispatchActivity.stop(token: token)
            // Closed, not removed: the row stays listed.
            self.activityLedger.close(token: token)
        }

        self.permissions.trace = { Trace.line($0) }
        // A decision is something the run did, so it goes in the same feed.
        self.permissions.onDecided = { [weak self] source, line in
            guard let self else { return }
            self.dispatchActivity.note(token: source.token, line: line)
            if let runID = UUID(uuidString: source.token) {
                self.lookups.note(runID, activity: line)
            }
        }
        // An ended lookup's child is gone; answer any question it was blocked on.
        self.lookups.onClosed = { [weak self] run in
            guard let self else { return }
            self.permissions.cancelRun(token: run.id.uuidString.lowercased())
            self.appendLookupOutcome(run)
            self.recordLookupJob(run)
        }
        self.lookups.onTaskResumed = { [weak self] runID in
            self?.linkResumedRun(runID, boardTaskID: nil)
        }
        self.lookups.onSessionKnown = { [weak self] run, sessionID in
            self?.recordSession(sessionID, of: run)
        }
        self.lookups.sessionOfRun = { [weak self] run in
            run.scope.boardID.flatMap { id in self?.boards.first { $0.id == id }?.session(ofRun: run.id)?.id }
        }
        // A rehydrated dispatch fires no `onRecorded`, so seed the mirror here.
        self.awaiting = tracker.openBySession
        // A dispatch that survived a relaunch is listed in Activity too.
        for (sessionID, open) in tracker.openBySession {
            for dispatch in open {
                self.activityLedger.record(sessionID: sessionID, token: dispatch.token,
                                           brief: dispatch.brief, at: dispatch.dispatchedAt)
            }
        }

        self.lookups.permissionHandler = { [weak self] run in
            guard let self else { return nil }
            let source = PermissionBroker.Source(
                boardName: self.displayName(forSessionID: run.scope.sessionID),
                sessionID: run.scope.sessionID, cwd: run.cwd,
                briefExcerpt: run.brief, token: run.id.uuidString.lowercased())
            let broker = self.permissions
            return { request in await broker.ask(request, from: source) }
        }

        seedActivityFromRehydratedState()
    }

    /// Seeds Activity from rehydrated state so in-flight work does not sit above an empty list. Each row says it predates this launch.
    private func seedActivityFromRehydratedState() {
        // Oldest first: `append` inserts at the head.
        let open = tracker.openBySession
            .flatMap { session, queue in queue.map { (session, $0) } }
            .sorted { $0.1.dispatchedAt < $1.1.dispatchedAt }
        for (sessionID, dispatch) in open {
            // This harness's run ended with the last Canvas, so close it at once instead of waiting for `pendingExpiry`.
            if let harness = headlessHarnessWhoseRunEndsWithCanvas(sessionID: sessionID) {
                tracker.withdraw(sessionID: sessionID, token: dispatch.token)
                append(.failure, "Work lost — \(displayName(forSessionID: sessionID))",
                       dispatch.brief
                       + "\n\nThis \(registry.displayName(for: harness)) run was still going when Bicycle last quit. Its process went "
                       + "with it, so there is no result to recover. The board's thread is intact — "
                       + "send the brief again to pick up where it left off.")
                continue
            }
            append(.sent, "Sent to \(displayName(forSessionID: sessionID)) before this launch — still awaiting",
                   dispatch.brief)
        }
        // Closed in the coordinator's `init`, before `onClosed` exists, so read them from `runs`.
        for run in lookups.runs where run.state == .failed(LookupCoordinator.restartReason) {
            append(.failure, "Background task failed before this launch",
                   "\(run.brief) — \(LookupCoordinator.restartReason)")
        }
    }

    // MARK: - Lifecycle

    public func start() {
        Trace.line("start() called")
        hookStatus = StopHookInstaller.status()
        refreshEventLogSize()
        // Before the watcher starts, so a card left `.extracting` is `.interrupted` before any new Stop event.
        outcomes.loadFromDisk()
        Trace.line("boards loaded: \(boards.count)")
        let watcher = StopEventWatcher { [weak self] event in
            self?.handle(event)
        }
        watcher.start()
        self.watcher = watcher

        for board in boards { considerAutoName(board: board) }
        reviewBoards()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reviewBoards()
                self?.retryUnmatched()
                self?.refreshHookStatus()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func reviewBoards() {
        // Never change selection in the update that reloaded the List: NSTableView reenters and the sidebar goes blank. An archived selection is valid.
        if !isValidSelection(selectedSessionID) {
            // `nil` (no boards yet) is valid: the sidebar has its own empty state.
            let next = replacementSelection(for: selectedSessionID)
            if next != selectedSessionID {
                Trace.line("selection reassigned \(selectedSessionID ?? "nil") -> \(next ?? "nil")"
                           + " (selection names nothing the sidebar can show)")
                Task { @MainActor in self.selectedSessionID = next }
            }
        }
    }

    /// The writer runs off the main actor, so the voice pipeline panel never sees it.
    public nonisolated(unsafe) var onWorkingMemorySeeded:
        (@Sendable (_ boardID: UUID, _ version: Int, _ characters: Int, _ trigger: String) -> Void)?

    /// `.loading` while a new board's L1 is written. After Talk opens, `.ready` once the keyword index is built.
    public func contextState(for boardID: UUID) -> BoardContextState {
        if talkWaitSkipped.contains(boardID) && !keywordIndexPending(for: boardID) { return .ready }
        if boardMemoryWriting.contains(boardID) { return .loading }
        return BoardContextState.combined(memory: .ready, index: boardIndexProgress[boardID])
    }

    /// This launch only. The L1 write, embedding and repository map keep running.
    public private(set) var talkWaitSkipped: Set<UUID> = []

    public func keywordIndexPending(for boardID: UUID) -> Bool {
        boardIndexProgress[boardID]?.keywordIndexPending ?? false
    }

    public func skipTalkWait(for boardID: UUID) {
        talkWaitSkipped.insert(boardID)
        Trace.line("talk wait skipped board=\(boardID.uuidString) by the person")
    }

    public static let boardMemoryWritingLine = "Updating knowledge base…"

    /// Off the main actor; holds Talk until it ends. One retry; a second failure opens Talk and shows in Activity.
    /// Runs on the knowledge base's agent, never an API route; no usable agent means nothing runs.
    func writeBoardMemory(_ board: Board) {
        guard let writer = boardMemoryWriter, !board.cwd.isEmpty,
              !boardMemoryWriting.contains(board.id) else { return }
        let boardID = board.id
        let repoPath = board.cwd
        let plan = boardMemoryPlan(board)
        let lines = seedLines
        let agentAvailable = agentAvailable
        boardMemoryWriting.insert(boardID)
        boardMemoryWritingIDs.insert(boardID)
        Task {
            var outcome = BoardMemoryWriter.Outcome.failed("not run")
            if let plan, !(await agentAvailable(plan.harness)) {
                let agent = KnowledgeBaseRunner.displayName(plan.harness)
                lines.trace("working memory board memory board=\(boardID.uuidString) waits: \(agent) is not "
                            + "installed or not signed in; the knowledge base run writes L1 once it is")
                append(.failure, "Knowledge base", KnowledgeBaseScheduler.waitsLine(agent: agent))
                boardMemoryWriting.remove(boardID)
                boardMemoryWritingIDs.remove(boardID)
                return
            }
            lines.trace("working memory board memory board=\(boardID.uuidString) route=cli harness="
                        + (plan?.harness.rawValue ?? "none"))
            for attempt in 1...2 {
                let started = Date()
                // Blocks for the whole agent run: keep it off the cooperative pool.
                outcome = await OffPool.run {
                    writer.write(boardID: boardID, repoPath: repoPath, plan: plan)
                }
                switch outcome {
                case let .written(characters, version):
                    lines.trace(BoardMemoryWriter.writtenLine(boardID: boardID, characters: characters,
                                                              version: version,
                                                              seconds: Date().timeIntervalSince(started)))
                    onWorkingMemorySeeded?(boardID, version, characters, "board memory")
                case let .failed(reason):
                    lines.trace(BoardMemoryWriter.failedLine(boardID: boardID, reason: reason)
                                + (attempt == 1 ? " retrying=yes" : ""))
                case .newerExists:
                    lines.trace(BoardMemoryWriter.skippedLine(boardID: boardID))
                }
                if case .failed = outcome { continue }
                break
            }
            if case let .failed(reason) = outcome {
                append(.failure, "Knowledge base not written", reason)
            }
            boardMemoryWriting.remove(boardID)
            boardMemoryWritingIDs.remove(boardID)
        }
    }

    func kbProgressChanged(_ line: String?, boardID: UUID) {
        guard kbLines[boardID] != line else { return }
        kbLines[boardID] = line
    }

    public func kbLine(for boardID: UUID) -> String? {
        kbLines[boardID]
    }

    public func isReadingRepo(for boardID: UUID) -> Bool {
        guard let line = kbLines[boardID] else { return false }
        return !KnowledgeBaseScheduler.isIdleLine(line)
    }

    /// Notes already written stay; the map runs again on the next open or launch.
    public func stopReadingRepo(for boardID: UUID) {
        kbScheduler?.cancel(boardID: boardID)
        kbLines[boardID] = nil
        Trace.line("knowledge base reading stopped board=\(boardID.uuidString) by the person")
    }

    /// Boards in the default workspace get no knowledge base.
    public var defaultWorkspacePath = SupportDirectories.defaultWorkspaceDirectory.path

    public func isDefaultWorkspace(_ folder: String) -> Bool {
        let standard = { (path: String) in
            URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return standard(folder) == standard(defaultWorkspacePath)
    }

    /// Re-reads modules changed since HEAD moved; maps a board with no map. An empty-folder board keeps its one-line L1 until files appear.
    public func boardOpened(_ board: Board) {
        guard !board.cwd.isEmpty, !isDefaultWorkspace(board.cwd) else { return }
        // The disk is the marker that survives.
        let record = try? memoryStore.readMemoryRecord(boardID: board.id)
        if record?.producedByJob == BoardMemoryWriter.emptyFolderProducedBy
            || record?.disk == BoardMemoryWriter.emptyFolderL1 {
            if !BoardMemoryWriter.folderIsEmpty(board.cwd) { startKnowledgeBase(board) }
            return
        }
        knowledgeBaseMigration.after { [kbScheduler] in
            kbScheduler?.refresh(boardID: board.id, repoPath: board.cwd, onlyIfHeadMoved: true)
        }
    }

    /// An empty folder gets `BoardMemoryWriter.emptyFolderL1` at once, with no agent run and no map.
    func startKnowledgeBase(_ board: Board) {
        guard !board.cwd.isEmpty else { return }
        if isDefaultWorkspace(board.cwd) {
            Trace.line("knowledge base skipped: default workspace board=\(board.id.uuidString)")
            return
        }
        if BoardMemoryWriter.folderIsEmpty(board.cwd) {
            writeEmptyFolderMemory(board)
            return
        }
        // A repository already summarized gives the board its L1's project part: no first L1 run.
        let repos = archivist?.reposDirectory ?? SupportDirectories.reposDirectory
        if RepoSummary.read(repoID: RepoIdentity.resolve(folder: board.cwd).repoID, in: repos) == nil {
            writeBoardMemory(board)
        } else {
            Trace.line("board memory: the repository's summary is shared board=\(board.id.uuidString)")
        }
        knowledgeBaseMigration.after { [kbScheduler] in kbScheduler?.build(boardID: board.id, repoPath: board.cwd) }
    }

    /// Clears notes, overview, summary and map state, keeps `repo.json`, and reads the whole base again.
    public func rebuildKnowledgeBase(repoID: String) {
        guard let kbScheduler else { return }
        let candidates = boards.filter { !$0.cwd.isEmpty }
        let recorded = RepoKnowledgeBase.readRecord(repoID: repoID, in: kbScheduler.repos)
        Task.detached(priority: .utility) { [knowledgeBaseMigration] in
            let board = candidates.first { RepoIdentity.resolve(folder: $0.cwd).repoID == repoID }
            guard let folder = board?.cwd ?? recorded?.foldersSeen.last else {
                Trace.line("knowledge base rebuild repo=\(repoID): no folder on this Mac")
                return
            }
            Trace.line("knowledge base rebuild repo=\(repoID) folder=\(folder)")
            knowledgeBaseMigration.after {
                kbScheduler.rebuild(boardID: board?.id ?? RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: kbScheduler.repos),
                                repoPath: folder)
            }
        }
    }

    /// While Talk is open the repository's base refreshes wait; a refresh that came due runs on close.
    public func talkChanged(repoPath: String, open: Bool) async {
        guard !repoPath.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        let (talkRepos, kbScheduler) = (self.talkRepos, self.kbScheduler)
        // Serial so an open and its close land in order; git runs off the main actor.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            TalkRepos.queue.async {
                let repoID = RepoIdentity.resolve(folder: repoPath).repoID
                if open {
                    talkRepos.insert(repoID)
                    Trace.line("knowledge base: Talk open repo=\(repoID)")
                } else if talkRepos.remove(repoID) {
                    Trace.line("knowledge base: Talk closed repo=\(repoID)")
                    kbScheduler?.talkClosed(repoID: repoID)
                }
                continuation.resume()
            }
        }
    }

    public nonisolated func isTalkOpen(repoID: String) -> Bool { talkRepos.contains(repoID) }

    private func writeEmptyFolderMemory(_ board: Board) {
        guard let writer = boardMemoryWriter else { return }
        let current = try? memoryStore.readMemoryRecord(boardID: board.id)
        let saved = writer.saveIfUnchanged(boardID: board.id, repoPath: board.cwd,
                                           markdown: BoardMemoryWriter.emptyFolderL1,
                                           producedBy: BoardMemoryWriter.emptyFolderProducedBy,
                                           expectedVersion: current?.version ?? 0,
                                           expectedDisk: current?.disk ?? "")
        seedLines.trace("working memory board memory: empty folder, written locally board=\(board.id.uuidString)"
                        + " saved=\(saved)")
    }

    public func boardIndexProgressChanged(_ progress: BoardEmbeddingProgress, boardID: UUID) {
        guard boardIndexProgress[boardID] != progress else { return }
        boardIndexProgress[boardID] = progress
    }

    public func boardMemoryLine(for boardID: UUID) -> String? {
        boardMemoryWriting.contains(boardID) ? Self.boardMemoryWritingLine : nil
    }

    public func boardIndexLine(for boardID: UUID) -> String? {
        boardIndexProgress[boardID]?.line
    }

    public func rewriteProjectOverview(boardID: UUID) {
        guard let board = boards.first(where: { $0.id == boardID }), !board.cwd.isEmpty,
              !isDefaultWorkspace(board.cwd) else { return }
        knowledgeBaseMigration.after { [kbScheduler] in
            kbScheduler?.rewriteOverview(boardID: board.id, repoPath: board.cwd)
        }
    }

    // MARK: - Dispatch

    public func send() {
        guard canSend, let session = selectedSession else { return }
        let text = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        sendBoardMessage(text, to: session)
    }

    /// Takes the destination explicitly: a message must never follow the selection to another agent.
    /// A voice turn when a voice route is there; otherwise it goes to the board's agent.
    public func sendTranscriptMessage(_ text: String, to session: AgentSession) {
        if let typedTurn, typedTurnsAvailable?(session) == true {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            typedTurn(trimmed, session)
            return
        }
        sendBoardMessage(text, to: session)
    }

    private func sendBoardMessage(_ rawText: String, to session: AgentSession) {
        guard canSendTranscriptMessage(to: session) else { return }
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // A brief larger than the correlation window can never be matched to its completion.
        guard text.utf8.count <= TranscriptScanner.maxBriefBytes else {
            append(.failure, "Brief too large",
                   "This brief is \(text.utf8.count / 1024) KB. Bicycle cannot reliably track "
                 + "completion above \(TranscriptScanner.maxBriefBytes / 1024) KB, so it was not sent. "
                 + "Put the detail in a file and reference it instead.")
            return
        }

        // Typed briefs go down the lookup lane, which mints and authors the island. The text stays in `brief`: the sheet can still be cancelled.
        guard let board = headlessBoard(for: session) else {
            append(.failure, "Not sent — \(session.name)", BoardlessSession().localizedDescription)
            return
        }
        guard let takeLookupLane = typedBriefTakesLookupLane else {
            append(.failure, "Not sent — \(board.name)",
                   "Bicycle has no dispatch surface for this brief.")
            return
        }
        takeLookupLane(text, lookupVerb(for: board), session)
    }

    struct BoardlessSession: LocalizedError {
        var errorDescription: String? { "This session belongs to no board, so there is no agent to send it to." }
    }

    // MARK: - Headless harness dispatch

    public func headlessBoard(for session: AgentSession) -> Board? {
        boards.first { $0.sessionID == session.sessionID }
    }

    /// The lane defaults to the registry's default harness, so it must be told.
    func lookupVerb(for board: Board) -> LookupVerb {
        switch board.target {
        case let .headless(agent, _): return agent
        }
    }

    /// The board decides the agent, not the voice tool input.
    public func lookupVerb(forSessionID sessionID: String) -> LookupVerb? {
        boards.first(where: { $0.sessionID == sessionID }).map { lookupVerb(for: $0) }
    }

    // MARK: - Headless boards on Codex

    /// Only when that harness's run is Canvas's own child and cannot outlive it.
    func headlessHarnessWhoseRunEndsWithCanvas(sessionID: String) -> HarnessID? {
        for board in boards {
            guard case let .headless(agent, _) = board.target, board.sessionID == sessionID,
                  let adapter = registry.adapter(for: agent),
                  !adapter.capabilities.runOutlivesCanvas else { continue }
            return agent
        }
        return nil
    }

    /// The board's record of a run's session and the working island it drives.
    private func recordSession(_ sessionID: String, of run: WorkRun) {
        guard let boardID = run.scope.boardID else { return }
        updateSessions(boardID) {
            $0.recordSession(sessionID, harness: run.verb, task: run.taskID, run: run.id,
                             islands: [WorkRun.workingIslandID(for: run)], cwd: run.cwd)
        }
        Trace.line("board session recorded board=\(boardID.uuidString.prefix(8)) session=\(sessionID)"
                   + " run=\(run.id.uuidString.lowercased().prefix(8))")
    }

    /// The island a run's answer landed in; a later question about it forks the run's session.
    public func recordIsland(_ islandID: String, producedBy runID: UUID) {
        guard let boardID = lookups.runs.first(where: { $0.id == runID })?.scope.boardID else { return }
        updateSessions(boardID) { $0.recordIsland(islandID, run: runID) }
    }

    private func updateSessions(_ boardID: UUID, _ change: (inout Board) -> Bool) {
        guard let index = boards.firstIndex(where: { $0.id == boardID }), change(&boards[index]) else { return }
        do {
            try boardStore.save(boards[index])
        } catch {
            append(.failure, "Board not saved — a follow-up may not find the agent session that made its island",
                   error.localizedDescription)
        }
    }

    public func cancelHeadlessWork(token: String) {
        guard let run = headlessRuns.removeValue(forKey: token) else { return }
        run.cancel.cancel()
        // Before the token is withdrawn, so no continuation waits on a dying process.
        permissions.cancelRun(token: token)
        tracker.withdraw(sessionID: run.sessionID, token: token)
        Trace.line("headless work cancelled token=\(token)")
    }

    /// Observable mirror of `DispatchTracker`, which must stay free of actors and UI.
    /// Every write re-reads the tracker, so the two never disagree.
    public private(set) var awaiting: [String: [PendingDispatch]] = [:]

    /// Reads the observed mirror, so a calling view is subscribed.
    public func pendingDispatches(for sessionID: String) -> [PendingDispatch] {
        awaiting[sessionID] ?? []
    }

    /// The only writer of `awaiting`.
    private func republishAwaiting(for sessionID: String) {
        let open = tracker.pending(for: sessionID)
        if open.isEmpty {
            awaiting.removeValue(forKey: sessionID)
        } else {
            awaiting[sessionID] = open
        }
    }

    // MARK: - One policy, one place

    /// The gate reads settings once per conversation; the broker reads `policy` per request, so a change reaches it at once.
    /// Never reads `VoiceTuningStore` here: a test-built manager must not inherit this machine's settings.
    public func applyVoiceTuning(_ settings: VoiceTuningSettings) {
        if permissions.policy != settings.dispatchPolicy {
            Trace.line("permission policy is now \(settings.dispatchPolicy.rawValue)")
            permissions.policy = settings.dispatchPolicy
        }
        // Read once per run: only the next lookup sees a change. A dialog choice overrides these for its run.
        lookups.applyDispatchDefaults(Dictionary(uniqueKeysWithValues: registry.ids.map {
            ($0, settings.dispatchDefaults(for: $0))
        }))
    }

    /// Never the uuid: nobody knows which run that is.
    func displayName(forSessionID sessionID: String) -> String {
        if let board = boards.first(where: { $0.sessionID == sessionID }), !board.name.isEmpty {
            return board.name
        }
        if let cwd = cwd(forSessionID: sessionID), !cwd.isEmpty {
            return (cwd as NSString).lastPathComponent
        }
        return "this board"
    }

    /// A transcript's path is derived from the cwd.
    func cwd(forSessionID sessionID: String) -> String? {
        if let board = boards.first(where: { $0.sessionID == sessionID }), !board.cwd.isEmpty {
            return board.cwd
        }
        return nil
    }

    // MARK: - Lookups

    /// `choice` governs this run only; nil uses the settings-backed defaults. `originIslandID` defaults to no claim:
    /// a missing arrow is the cheaper mistake than a wrong one.
    @discardableResult
    public func lookUp(_ brief: String, verb requestedVerb: LookupVerb? = nil, from session: AgentSession,
                       choice: DispatchChoice? = nil,
                       originIslandID: String? = nil,
                       subjectIslandID: String? = nil,
                       subjectBlockID: String? = nil,
                       purpose: WorkRun.Purpose = .person,
                       reader: String? = nil,
                       form: DispatchForm? = nil,
                       said: String? = nil,
                       presentation: JevAnswers.Presentation? = nil,
                       agentBrief: String? = nil,
                       runID: UUID = UUID(),
                       lane: TurnLane = .spoken,
                       taskID: UUID? = nil,
                       boardTaskID: UUID? = nil,
                       notepadOutput: Bool = false,
                       slides explicitSlides: SlidesRoute? = nil,
                       cwd explicitCwd: String? = nil,
                       freshSession: Bool = false,
                       personsRequest: Bool = true) -> WorkRun {
        let scope = conversationScope(for: session)
        // The app's router decides from the board, never from the words.
        let routeRequest = SlidesRouteRequest(
            boardID: scope.boardID, originIslandID: originIslandID, subjectIslandID: subjectIslandID)
        let slides = purpose != .person ? nil : explicitSlides ?? slidesRouter?(routeRequest)
        // A slides run writes its deck whatever `changes_project` scored; the route is the decision.
        var presentation = presentation
        if slides != nil {
            if presentation?.changesProject != nil { presentation?.changesProject = 1 }
            presentation?.skill = nil
            presentation?.twoWay = nil
        }
        // Found the way `conversationScope(for:)` finds it, so the two never disagree.
        let verb = requestedVerb ?? registry.defaultID
        let boardIndex = boards.firstIndex(where: { $0.sessionID == session.sessionID })
        // The joined task owns which session continues; a session a run is still writing to is forked instead.
        let joinedTask = boardTaskID.flatMap { id in scope.boardID.flatMap { boardTasks.task(id, boardID: $0) } }
        let capabilities = registry.adapter(for: verb)?.capabilities
        var resumeID: String?
        var source: String?
        if !freshSession, let boardIndex {
            switch boards[boardIndex].choose(taskRuns: joinedTask?.runIDs ?? [],
                                             islandID: subjectIslandID ?? originIslandID, harness: verb,
                                             personsRequest: personsRequest) {
            case let .resume(id, _) where capabilities.map({ $0.resume != .none }) == true
                && !lookups.runs.contains(where: { !$0.state.isTerminal && ($0.resumeID == id || $0.sessionID == id) }):
                resumeID = id
            case let .resume(id, _), let .fork(id, _):
                if capabilities?.forksOwnContinuation == true { source = id }
            case .fresh:
                break
            }
        }
        // A continued session works in its own folder, and starts fresh when that folder is gone.
        // A fresh one works in the caller's folder, the deck's, or the board's.
        let continuedFolder = (resumeID ?? source).flatMap { id in
            boardIndex.flatMap { boards[$0].sessions?.first { $0.id == id } }
        }.map { $0.cwd ?? session.cwd }
        if let folder = continuedFolder, !FileManager.default.fileExists(atPath: folder) {
            resumeID = nil
            source = nil
        }
        let runCwd = (resumeID ?? source).flatMap { _ in continuedFolder }
            ?? explicitCwd ?? slides?.folder ?? session.cwd
        let forksParent = capabilities?.forksParentSession == true
        Trace.line("lookup session harness=\(verb.rawValue) persons_request=\(personsRequest) "
                   + "task=\(joinedTask.map { BoardTaskStore.traceID($0.id) } ?? "none") "
                   + (resumeID.map { "resume=\($0) reason=task or board origin" }
                      ?? source.map { "fork=\($0) reason=island \(subjectIslandID ?? originIslandID ?? "") or busy session" }
                      ?? "fresh"))

        let run = lookups.start(brief: brief, cwd: runCwd,
                                parentSessionID: forksParent ? source : nil, resumeID: resumeID, forkSessionID: source,
                                scope: scope, verb: verb, choice: choice,
                                originIslandID: originIslandID,
                                result: ResultDestination(amends: subjectIslandID.map { Address(surface: $0, part: subjectBlockID) }),
                                purpose: purpose, reader: reader,
                                form: form, said: said, presentation: presentation,
                                originalRequestBrief: brief, agentBrief: agentBrief, runID: runID,
                                lane: lane, taskID: taskID, joinedTaskIslands: joinedTask?.islandIDs ?? [])
        // The run belongs to a board task: the turn's route (Decide routes every instruction that sends work),
        // else the work task's board task.
        if purpose == .person, let boardID = scope.boardID {
            let known = lookups.tasks.first { $0.id == run.taskID }?.boardTaskID
            let (linked, source): (BoardTask?, String) =
                if boardTaskID == BoardTask.noTaskID { (nil, "turn routed to none") }
                else if let boardTaskID, let task = boardTasks.task(boardTaskID, boardID: boardID) { (task, "turn") }
                else if let known, let task = boardTasks.task(known, boardID: boardID) { (task, "work-task") }
                else { (nil, "no route") }
            if let boardTask = linked {
                lookups.linkBoardTask(run.taskID, to: boardTask.id)
                boardTasks.addRun(run.id, to: boardTask.id, boardID: boardID)
                onRunLinkedToBoardTask?(boardID, boardTask.id)
                Trace.line("task run linked task=\(BoardTaskStore.traceID(boardTask.id)) label=\(boardTask.label) "
                           + "run=\(run.id.uuidString.lowercased()) source=\(source)")
            } else if boardTaskID == BoardTask.noTaskID {
                Trace.line("task run linked task=none run=\(run.id.uuidString.lowercased()) source=\(source)")
            }
            onPersonRunStarted?(boardID, brief)
            // One instruction, two outputs; the result is written into the notepad when the run ends.
            if notepadOutput {
                lookups.markResultsToNotepad(run.taskID)
                Trace.line("task notepad output run=\(run.id.uuidString.lowercased())"
                           + " task=\(linked.map { BoardTaskStore.traceID($0.id) } ?? "none")")
                onNotepadOutput?(boardID, linked?.id)
            }
        }
        if let slides {
            Trace.line("slides run=\(run.id.uuidString.lowercased()) folder=\(slides.folder)"
                       + " canvas_owned=\(slides.canvasOwned)")
        }
        // A lookup gets an Activity row like every dispatch. `start` has no callback; this is its only caller.
        append(.sent, "Sent to \(registry.displayName(for: verb)) — \(Self.clip(brief, 60))", brief)
        return run
    }

    /// Jev decides whether a turn is a yes; no word lists. A `.confirm` with no open task is dropped.
    public func routeDispatch(brief: String, utterance: String?, proposal: TaskProposal?,
                              from session: AgentSession,
                              confirmsNewWork: Bool = false, namesRoute: Bool = false,
                              targetTask: UUID? = nil,
                              changesProject: Double? = nil, op: UUID? = nil) -> TaskDispatchRoute {
        // The task the decider named, if still open; else the newest open task.
        let scope = conversationScope(for: session)
        // Words to running work carry what came with them on the turn.
        let given = op.map(TurnRecords.attachments(for:)) ?? []
        // A refine sent to a just-finished task resumes it, never another running task.
        if let targetTask, lookups.openTask(id: targetTask, in: scope) == nil,
           let finished = lookups.lastFinishedTask(in: scope), finished.id == targetTask,
           proposal == .refine {
            let words = utterance?.isEmpty == false ? utterance! : TaskEvent.strippingSubject(brief)
            return .event(lookups.followUp(TaskEvent.askAgent(words, by: WorkTask.person).carrying(given),
                                           to: finished.id, changesProject: changesProject))
        }
        let task = targetTask.flatMap { lookups.openTask(id: $0, in: scope) } ?? lookups.openTask(in: scope)
        if let task, let event = TaskEvent.resolve(proposal: proposal, utterance: utterance,
                                                   brief: brief, openTask: task, namesRoute: namesRoute) {
            return .event(lookups.send(event.carrying(given), to: task.id))
        }
        // A refine continues the finished work's session.
        let words = utterance?.isEmpty == false ? utterance! : TaskEvent.strippingSubject(brief)
        if proposal == .refine, !namesRoute, !TaskEvent.isVideoRequest(words),
           let finished = lookups.lastFinishedTask(in: scope) {
            return .event(lookups.followUp(TaskEvent.askAgent(words, by: WorkTask.person).carrying(given),
                                           to: finished.id, changesProject: changesProject))
        }
        if proposal == .confirm {
            Trace.line("task event confirm found no open task; dropped — a yes starts no agent")
            return .dropConfirmation
        }
        if proposal == .refine {
            // It named running work that has ended, so it is new work and is asked about.
            if confirmsNewWork {
                Trace.line("task event refine found no open task; asking before opening one")
                return .needsConfirmation
            }
            Trace.line("task event refine found no open task; opening one")
        }
        return .openTask
    }

    /// The author's question is a board job about the island it writes. `Board.choose` forks the session that
    /// made that island, so the person's run is never sent it; otherwise it starts fresh.
    /// The job line and the question's section are the general pack's (`author-question-job.md`).
    public func askBoardAgent(_ question: String, from session: AgentSession, islandID: String? = nil) async -> String? {
        guard let boardID = conversationScope(for: session).boardID,
              let job = PresentationSkillRegistry.shared.general().presentation
                .job("author_question", filling: ["question": question]),
              let run = run(BoardJob(boardID: boardID, words: [], islandID: islandID, job: job.line,
                                     howTo: job.howTo, title: question, purpose: .author))
        else { return nil }
        return await lookups.answer(for: run.id)?.detail
    }

    private func storeChangeRun(boardID: UUID, _ change: (inout [BoardChangeRun]) -> Void) {
        guard let index = boards.firstIndex(where: { $0.id == boardID }) else { return }
        var runs = boards[index].changeRuns ?? []
        change(&runs)
        boards[index].changeRuns = runs.isEmpty ? nil : runs
        do {
            try boardStore.save(boards[index])
        } catch {
            Trace.line("board change run not saved board=\(boardID.uuidString): \(error.localizedDescription)")
        }
    }

    /// Clipped on a whitespace boundary where there is one.
    static func clip(_ text: String, _ limit: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard flat.count > limit else { return flat }
        let head = flat.prefix(limit)
        let cut = head.lastIndex(of: " ").map { head[head.startIndex..<$0] } ?? head
        return cut.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// The board's own session first, then a session its runs made. An empty id matches nothing.
    nonisolated static func boardID(forSessionID sessionID: String, in boards: [Board]) -> UUID? {
        guard !sessionID.isEmpty else { return nil }
        return boards.first { $0.sessionID == sessionID }?.id
            ?? boards.first { $0.hasSession(sessionID) }?.id
    }

    /// Skips failed or cancelled runs, `.author` runs and runs with no board. A job lost to a quit is not retried.
    private func recordLookupJob(_ run: WorkRun) {
        guard case let .answered(answer) = run.state,
              run.purpose != .author,
              let boardID = run.scope.boardID
        else { return }
        let job = BackgroundJobResult(
            boardID: boardID,
            jobID: run.id.uuidString.lowercased(),
            brief: run.brief,
            sessionID: run.scope.sessionID,
            repoPath: run.cwd,
            finishedAt: run.finishedAt ?? Date(),
            content: .lookup(answer)
        )
        let facts = self.facts
        let label = String(run.brief.prefix(80))
        // Off the main actor: the writer can take seconds and takes a file lock.
        DispatchQueue.global(qos: .utility).async {
            // A job the memory manager runs reports its own failure, so it is not logged twice.
            let reportsItself = (facts as? any MemoryManagerReporting)?.runsManager(for: job) ?? false
            facts.recordJobFinished(job) { outcome in
                if !reportsItself, case let .failed(detail) = outcome {
                    Task { @MainActor [weak self] in
                        self?.append(.failure, "Fact store issue", "lookup \"\(label)\": \(detail)")
                    }
                }
            }
        }
    }

    /// Uses `lookups.onClosed`: taking `onAnswered`/`onFailed`/`onCancelled` would steal `AppModel`'s voice announcement.
    private func appendLookupOutcome(_ run: WorkRun) {
        switch run.state {
        case let .answered(answer):
            append(.finished, "Task completed — \(Self.clip(answer.spoken, 80))", answer.spoken)
        case let .failed(reason):
            append(.failure, "Background task failed", "\(run.brief) — \(reason)")
        case .cancelled:
            append(.info, "Background task cancelled", run.brief)
        case .queued, .running:
            break
        }
    }

    /// `nil` on a quiet turn. `now` is a test seam for the elapsed times.
    public func inFlightSummary(for sessionID: String, now: Date = Date()) -> String? {
        InFlightDigest.summary(lookups: lookups.runs(inScopeOf: sessionID),
                               dispatches: pendingDispatches(for: sessionID),
                               now: now)
    }

    /// A model may not start a second active lookup with the same brief on the same conversation.
    public func hasEquivalentLookupInFlight(_ brief: String, for sessionID: String) -> Bool {
        let requested = Self.normalizedLookupBrief(brief)
        guard !requested.isEmpty else { return false }
        return lookups.runs(inScopeOf: sessionID).contains { run in
            let original = run.requestBrief
            guard Self.normalizedLookupBrief(original) == requested else { return false }
            if case .queued = run.state { return true }
            if case .running = run.state { return true }
            return false
        }
    }

    private static func normalizedLookupBrief(_ brief: String) -> String {
        brief.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The app takes the pasted images the brief carries off the board.
    public var onPersonRunStarted: (@MainActor (UUID, String) -> Void)?

    /// The app removes the task's unused draft briefs.
    public var onRunLinkedToBoardTask: (@MainActor (UUID, UUID) -> Void)?

    /// A refine belongs to its work task's board task, whatever the turn was routed to; else the turn's routed task.
    public func linkResumedRun(_ runID: UUID, boardTaskID: UUID?, instruction: String? = nil) {
        guard let run = lookups.runs.first(where: { $0.id == runID }),
              let work = lookups.tasks.first(where: { $0.id == run.taskID }),
              let boardID = work.scope.boardID else { return }
        let (task, source): (BoardTask?, String) =
            if let known = work.boardTaskID, let task = boardTasks.task(known, boardID: boardID) {
                (task, "work-task")
            } else if let boardTaskID, boardTaskID != BoardTask.noTaskID,
                      let task = boardTasks.task(boardTaskID, boardID: boardID) {
                (task, "turn")
            } else { (nil, "none") }
        guard let task else {
            Trace.line("task run linked task=none run=\(runID.uuidString.lowercased()) source=none resumed=yes")
            return
        }
        lookups.linkBoardTask(work.id, to: task.id)
        boardTasks.addRun(runID, to: task.id, boardID: boardID)
        if let instruction, !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            boardTasks.addNote(instruction, to: task.id, boardID: boardID)
        }
        onRunLinkedToBoardTask?(boardID, task.id)
        Trace.line("task run linked task=\(BoardTaskStore.traceID(task.id)) label=\(task.label) "
                   + "run=\(runID.uuidString.lowercased()) source=\(source) resumed=yes"
                   + (instruction == nil ? "" : " instruction=added"))
    }

    public func conversationScope(for session: AgentSession) -> ConversationScope {
        if let board = boards.first(where: { $0.sessionID == session.sessionID }) {
            return .board(id: board.id, sessionID: session.sessionID)
        }
        return .session(id: session.sessionID)
    }

    /// Installed by the app: what the board shows, which only its canvas can read.
    public var boardViews: (@MainActor (_ boardID: UUID, _ notepad: Bool) -> [String])?
    public var boardIsland: (@MainActor (_ boardID: UUID, _ islandID: String) -> TaskBrief.Island?)?

    /// The board half of every agent brief; `since` is when the card it is sent from opened.
    public func agentBriefBoard(boardID: UUID?, islandID: String? = nil, notepad: Bool = false,
                                views extra: [String] = [], since: Date? = nil) -> TaskBrief.Board {
        let board = boards.first { $0.id == boardID }
        let scope = board.map { ConversationScope.board(id: $0.id, sessionID: $0.sessionID) }
        let island = board.flatMap { board in islandID.flatMap { boardIsland?(board.id, $0) } }
        let views = (board.flatMap { boardViews?($0.id, notepad) } ?? []) + extra
        return TaskBrief.Board(ledger: conversationLedger, scope: scope, since: since, name: board?.name, island: island,
                               views: views)
    }

    /// Every `claude -p` run writes a Stop event into the user's spool; this drops lookup run ids only.
    /// A headless board's id is not dropped: its Stop event completes the brief the pane is waiting on.
    public func isCanvasOwned(sessionID: String) -> Bool {
        lookups.isCanvasRun(sessionID: sessionID)
    }

    // MARK: - Completion

    /// Internal for tests: a Stop event closes a live child's stdin.
    func handle(_ event: StopEvent) {
        let prompt = event.promptID
        // Before the Canvas-owned filter: that filter drops exactly the run this closes. Claude Code withholds `result` until it
        // next reads stdin. `closeOnStopEvent`, not `close`: a turn ending is not a run ending.
        stdinChannels.closeOnStopEvent(sessionID: event.sessionID)
        if isCanvasOwned(sessionID: event.sessionID) {
            // Canvas's own run; its answer came on stdout.
            Trace.line("lookup dropped Stop event session=\(event.sessionID) prompt=\(prompt) — Canvas's own run")
            return
        }
        Trace.line("Stop event received session=\(event.sessionID) prompt=\(prompt)")
        // The coordinator fires `onCorrelated` (the single Activity row) before this returns.
        outcomes.handle(event, promptIDForToken: Self.promptID)

        // Without prompt_id completion detection cannot work; say so once.
        if tracker.sawEventWithoutPromptID, !warnedAboutPromptID {
            warnedAboutPromptID = true
            append(.failure, "Completion detection unavailable",
                   "This Claude Code build's Stop events carry no prompt_id, so Bicycle "
                 + "cannot tell which dispatch finished. Sending still works.")
        }
    }

    private var warnedAboutPromptID = false

    /// The manual setup path edits settings.json outside Canvas; without this, detection never turns on. Also catches removal.
    private func refreshHookStatus() {
        let current = hookStatusProbe()
        guard current != hookStatus else { return }
        let wasEnabled = completionDetectionEnabled
        hookStatus = current

        if completionDetectionEnabled, !wasEnabled {
            watcher?.start()
            hookMessage = "Stop hook detected — completion detection is on."
            append(.info, "Completion detection on", "Found the hook in ~/.claude/settings.json.")
        } else if !completionDetectionEnabled, wasEnabled {
            watcher?.stop()
            let orphaned = tracker.clearAll()
            hookMessage = "Stop hook is no longer installed."
            append(.info, "Completion detection off",
                   orphaned > 0
                       ? "The hook was removed; stopped waiting on \(orphaned) dispatch\(orphaned == 1 ? "" : "es")."
                       : "The hook is no longer in ~/.claude/settings.json.")
        }
        refreshEventLogSize()
    }

    private func retryUnmatched() {
        // A timer-retried correlation also gets a card and an Activity row.
        outcomes.retryUnmatched(promptIDForToken: Self.promptID)
        for lost in tracker.expirePending() {
            append(.failure, "Outcome unknown",
                   "Bicycle stopped tracking a brief after "
                 + "\(Int(DispatchTracker.pendingExpiry / 60)) minutes without a matching "
                 + "completion. It may still be running — check the session.\n\n" + lost.brief)
        }
    }

    /// One row per correlated dispatch; the card's later state lives on the card, not in a second row.
    private func report(_ card: OutcomeCard) {
        append(.finished, card.sessionName, OutcomeCard.activityLine(for: card), singleLine: true)
    }

    public func isAwaiting(_ session: AgentSession) -> Bool {
        !session.sessionID.isEmpty && tracker.isAwaiting(session.sessionID)
    }

    /// Raw JSONL matching failed on briefs with newlines, quotes or backslashes.
    nonisolated private static func promptID(_ path: String, _ token: String, _ offset: UInt64) -> String? {
        TranscriptScanner.promptID(inTranscriptAt: path, matchingToken: token, after: offset)
    }

    // MARK: - Hook on/off

    public var completionDetectionEnabled: Bool { hookStatus == .installed }

    /// Refreshed on demand (two stat calls).
    public private(set) var eventLogBytes: Int = 0

    /// `AppModel` owns the consent dialog and calls this after it. Off removes the hook and stops the watcher.
    public func setCompletionDetection(_ enabled: Bool) {
        enabled ? installHook() : uninstallHook()
        // Off orphans outstanding work: re-enabling tails from EOF. Say so.
        if !completionDetectionEnabled, tracker.totalPending > 0 {
            let orphaned = tracker.clearAll()
            append(.info, "Stopped waiting on \(orphaned) dispatch\(orphaned == 1 ? "" : "es")",
                   "Completion detection was turned off; Bicycle can no longer tell when they finish.")
        }
        refreshEventLogSize()
    }

    public func refreshEventLogSize() {
        eventLogBytes = StopHookInstaller.eventLogSize()
    }

    public func clearEventLog() {
        do {
            try StopHookInstaller.clearEventLog()
            refreshEventLogSize()
            hookMessage = "Captured events cleared."
        } catch {
            hookMessage = error.localizedDescription
        }
    }

    /// The pasteboard is AppKit, so the caller copies. Canvas never writes settings.json on this path.
    public func prepareManualInstall() -> String? {
        do {
            try StopHookInstaller.prepareForManualInstall()
            let instructions = StopHookInstaller.manualInstructions()
            let text = instructions.steps + "\n\n" + instructions.hookJSON
            hookMessage = "Instructions copied. Bicycle will not touch settings.json."
            append(.info, "Manual setup copied to clipboard",
                   "Edit \(instructions.settingsPath) yourself:\n\n" + text)
            return text
        } catch {
            hookMessage = error.localizedDescription
            append(.failure, "Could not prepare manual setup", error.localizedDescription)
            return nil
        }
    }

    // MARK: - Hook installation

    public func installHook() {
        do {
            let backup = try StopHookInstaller.install()
            hookStatus = StopHookInstaller.status()
            watcher?.start()
            if let backup {
                hookMessage = "Installed. Backed up settings.json to \(backup.lastPathComponent)."
                append(.info, "Stop hook installed", "Backup: \(backup.path)")
            } else {
                hookMessage = "Already installed — settings.json untouched."
            }
        } catch {
            hookMessage = error.localizedDescription
            append(.failure, "Stop hook install failed", error.localizedDescription)
        }
    }

    public func uninstallHook() {
        do {
            let backup = try StopHookInstaller.uninstall()
            hookStatus = StopHookInstaller.status()
            // Nothing keeps running after the user switches it off.
            watcher?.stop()
            hookMessage = backup == nil
                ? "Nothing to remove."
                : "Off. Backed up settings.json to \(backup!.lastPathComponent)."
            if backup != nil { append(.info, "Completion detection off", "Hook removed from settings.json") }
        } catch {
            hookMessage = error.localizedDescription
        }
    }

    // MARK: -

    /// Newest first, so the oldest is dropped. Bounded because every dispatch, lookup and permission decision writes a row.
    public static let maxLogEntries = 100

    func append(_ kind: LogEntry.Kind, _ title: String, _ detail: String, singleLine: Bool = false) {
        log.insert(LogEntry(kind: kind, title: title, detail: detail, singleLine: singleLine), at: 0)
        if log.count > Self.maxLogEntries { log.removeLast(log.count - Self.maxLogEntries) }
    }

    // MARK: - Outcome cards

    /// Re-reads the same stored `TurnWindow`, not a newly derived one.
    public func retryOutcome(_ card: OutcomeCard) {
        outcomes.retry(cardID: card.id)
    }

    /// For launch-time problems found before this manager existed.
    public func noteStartupIssue(_ title: String, _ detail: String) {
        append(.failure, title, detail)
    }

    // MARK: - Boards

    /// The one rule for valid selections: a new kind of sidebar row must be valid here too.
    public func isValidSelection(_ id: String?) -> Bool {
        guard let id else { return false }
        if boards.contains(where: { $0.id.uuidString == id }) { return true }
        return archiveSessions.contains { $0.sessionID == id }
    }

    public var selectedBoard: Board? {
        guard let selectedSessionID else { return nil }
        return boards.first { $0.id.uuidString == selectedSessionID }
    }

    /// A synthetic session with the board's folder and pinned id. Never `nil`; optional for callers.
    public func session(for board: Board) -> AgentSession? {
        boardSession(board)
    }

    /// Pinned, not fresh per call: the voice panel scopes its phase to this id.
    private func boardSession(_ board: Board) -> AgentSession {
        AgentSession(
            pid: nil, backgroundID: nil, cwd: board.cwd, kind: "headless",
            startedAt: board.createdAt, sessionID: board.sessionID,
            name: board.name, activity: nil
        )
    }

    /// Goes through the same resolution as `selectedSession`, or moving between a board and its session would end the conversation.
    public func sessionID(forSelection id: String?) -> String? {
        guard let id else { return nil }
        if let board = boards.first(where: { $0.id.uuidString == id }) {
            return session(for: board)?.id
        }
        return id
    }

    /// What the outcome cards are scoped by.
    public var resolvedSelectionID: String? { sessionID(forSelection: selectedSessionID) }

    /// Board, checkout and pinned conversation id stay; only the harness changes.
    public func changeHarness(of board: Board, to agent: Board.Agent) {
        guard let index = boards.firstIndex(where: { $0.id == board.id }) else { return }
        guard case let .headless(current, pinned) = boards[index].target, current != agent else { return }

        boards[index].target = .headless(agent: agent, sessionID: pinned)
        let updated = boards[index]
        do {
            try boardStore.save(updated)
        } catch {
            append(.failure, "Board not saved — its harness change will not survive a relaunch",
                   error.localizedDescription)
        }
        Trace.line("board \(board.id) harness changed \(current.rawValue) -> \(agent.rawValue)")
    }

    public func hasNoProject(boardID: UUID) -> Bool {
        guard let board = boards.first(where: { $0.id == boardID }) else { return false }
        return board.cwd.isEmpty || isDefaultWorkspace(board.cwd)
    }

    /// Takes the picked folder. The old folder's agent sessions are not resumed; the knowledge base starts fresh.
    /// `nil` when the board already has a project.
    @discardableResult
    public func setProjectFolder(boardID: UUID, to folder: String) -> Board? {
        guard let index = boards.firstIndex(where: { $0.id == boardID }), hasNoProject(boardID: boardID),
              !folder.isEmpty, !isDefaultWorkspace(folder) else { return nil }
        boards[index].cwd = folder
        boards[index].sessions = nil
        let updated = boards[index]
        Trace.line("board canvasignore board=\(boardID.uuidString.prefix(8)) "
                   + "outcome=\(CanvasIgnoreDefaults.ensure(folder: folder))")
        do {
            try boardStore.save(updated)
        } catch {
            append(.failure, "Board not saved — its project folder will not survive a relaunch",
                   error.localizedDescription)
        }
        startKnowledgeBase(updated)
        Trace.line("board \(boardID) project folder set folder=\(folder)")
        return updated
    }

    public func boardsNotUsing(_ agent: Board.Agent) -> [Board] {
        boards.filter {
            if case let .headless(current, _) = $0.target { current != agent } else { false }
        }
    }

    /// Empty when `declined` is `agent`: the person already chose to leave boards where they are.
    public func boardsToOfferMoving(to agent: Board.Agent, declined: Board.Agent?) -> [Board] {
        guard declined != agent else { return [] }
        return boardsNotUsing(agent)
    }

    public func moveBoards(to agent: Board.Agent) {
        for board in boardsNotUsing(agent) { changeHarness(of: board, to: agent) }
    }

    /// Later reloads and tests; the first load is in `init`.
    public func loadBoards() {
        do {
            boards = try boardStore.loadAll()
            Trace.line("boards loaded: \(boards.count)")
        } catch {
            append(.failure, "Boards could not be loaded", error.localizedDescription)
        }
        restoreBoardActivity()
    }

    /// Idempotent: called from `loadBoards` and when `boardActivity` is installed. Only the pane's list is rebuilt here.
    /// Only the board in front is restored; others when opened.
    private func restoreBoardActivity() {
        guard let board = selectedBoard else {
            Trace.line("activity restore deferred boards=\(boards.count) reason=no-board-open")
            return
        }
        restoreActivityIfNeeded(board.id, deferred: false)
    }

    private var activityRestoredBoards: Set<UUID> = []

    /// `deferred` is true for a board that opens after launch.
    private func restoreActivityIfNeeded(_ boardID: UUID, deferred: Bool) {
        guard let boardActivity, !activityRestoredBoards.contains(boardID) else { return }
        activityRestoredBoards.insert(boardID)
        let start = Date()
        let result = lookups.restore(boardActivity.runs(boardID: boardID))
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Trace.line("lookup runs restored board=\(boardID.uuidString.prefix(8)) runs=\(result.added) "
                   + "interrupted=\(result.interrupted) deferred=\(deferred) elapsed_ms=\(ms) "
                   + "boards_left=\(max(0, boards.count - activityRestoredBoards.count))")
    }

    /// One board per main-loop turn. The sidebar's run status reads `lookups.runs`, so unopened boards still show failed runs.
    public func restoreAllBoardActivityInBackground() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            for id in self?.boards.map(\.id) ?? [] {
                self?.restoreActivityIfNeeded(id, deferred: true)
                await Task.yield()
            }
        }
    }

    /// Selects even if saving fails; the log says it will not survive relaunch. `resuming` makes the person's session the board's
    /// continuation and opening summary. `selects` false adds a board without opening it.
    @discardableResult
    public func createBoard(name: String, cwd: String, target: Board.Target,
                            autoNamed: Bool = false,
                            resuming resumed: ResumedSession? = nil, introduction: String? = nil,
                            selects: Bool = true) -> Board {
        var board = Board(name: name, cwd: cwd, target: target, autoNamed: autoNamed)
        if let resumed {
            board.recordSession(resumed.session.id, harness: resumed.session.harness, task: nil, run: nil, origin: true,
                                cwd: resumed.session.cwd)
            board.resumedSession = .init(harness: resumed.session.harness, id: resumed.session.id,
                                         cwd: resumed.session.cwd)
        }
        // A folder with no `.canvasignore` gets the default one before its first index.
        if !cwd.isEmpty {
            Trace.line("board canvasignore board=\(board.id.uuidString.prefix(8)) "
                       + "outcome=\(CanvasIgnoreDefaults.ensure(folder: cwd))")
        }
        boards.append(board)
        do {
            try boardStore.save(board)
        } catch {
            append(.failure, "Board not saved — it will not survive a relaunch", error.localizedDescription)
        }
        // No repository seed. The repository map starts here; its reduce waits for the first L1.
        startKnowledgeBase(board)
        keepOpeningSummary([resumed?.digest, introduction].compactMap { $0 }.joined(separator: "\n\n"),
                           on: board, introduction: introduction?.count ?? 0)
        importOriginSession(board.id, session: resumed?.session)
        onBoardCreated?(board)
        // The guide tour makes its chat replay board unseen.
        if selects { selectedSessionID = board.id.uuidString }
        Trace.line("board created \(board.id) target=\(target.lane) autoNamed=\(autoNamed)")
        return board
    }

    /// The whole session a board was made from goes into its conversation (the ledger, which briefs and the voice
    /// read) and its knowledge base (the session document, which retrieval indexes).
    /// Once per board; an older board gets it, and its origin mark, when it opens.
    private func importOriginSession(_ boardID: UUID, session known: RecentAgentSession? = nil) {
        guard let index = boards.firstIndex(where: { $0.id == boardID }),
              let ref = boards[index].resumedSession, ref.imported != true,
              let reader = RecentAgentSessions.reader(for: ref.harness) else { return }
        boards[index].resumedSession?.imported = true
        boards[index].recordSession(ref.id, harness: ref.harness, task: nil, run: nil, origin: true, cwd: ref.cwd)
        if let entry = boards[index].sessions?.firstIndex(where: { $0.id == ref.id }) {
            boards[index].sessions?[entry].origin = true
        }
        do {
            try boardStore.save(boards[index])
        } catch {
            append(.failure, "Board not saved — its session is imported again when it next opens",
                   error.localizedDescription)
        }
        let scope = ConversationScope.board(id: boardID, sessionID: boards[index].sessionID)
        let ledger = conversationLedger, archivist = archivist
        Task.detached(priority: .utility) {
            guard let session = known ?? reader.session(id: ref.id, cwd: ref.cwd) else {
                Trace.line("board session import board=\(boardID.uuidString.prefix(8)) session=\(ref.id) outcome=not found")
                return
            }
            let transcript = reader.transcript(of: session, whole: true)
            var written = 0
            for turn in transcript.turns where !turn.text.isEmpty {
                // The agent's replies are context, never Bicycle's own words.
                if (try? ledger?.recordTurn(scope, speaker: turn.role == .user ? .user : .agent, text: turn.text)) != nil {
                    written += 1
                }
            }
            archivist?.saveSession(boardID: boardID, sessionID: ref.id, title: session.title,
                                   markdown: RecentAgentSessions.markdown(transcript, of: session,
                                                                          agentName: reader.agentName))
            Trace.line("board session import board=\(boardID.uuidString.prefix(8)) harness=\(ref.harness.rawValue)"
                       + " session=\(ref.id) turns=\(transcript.turns.count) written=\(written)")
        }
    }

    /// Written before the board's first voice turn. Nothing when both are absent.
    private func keepOpeningSummary(_ text: String, on board: Board, introduction: Int) {
        guard !text.isEmpty else { return }
        let scope = ConversationScope.board(id: board.id, sessionID: board.sessionID)
        do {
            try conversationLedger?.recordSummary(scope, summary: ConversationSummary(text: text,
                                                                                      coversThroughEventID: 0))
            Trace.line("board opening summary board=\(board.id.uuidString.prefix(8)) chars=\(text.count) "
                       + "introduction=\(introduction) chars")
        } catch {
            Trace.line("board opening summary not saved board=\(board.id.uuidString.prefix(8)): "
                       + error.localizedDescription)
        }
    }

    @discardableResult
    public func createBoard(inFolder cwd: String, agent: Board.Agent, introduction: String? = nil) -> Board {
        return createBoard(name: BoardFunName.make(avoiding: boards.map(\.name)), cwd: cwd,
                           target: .headless(agent: agent, sessionID: UUID()), autoNamed: true,
                           introduction: introduction)
    }

    /// Set only with the hidden `syncBoardsToCloud` setting on.
    @ObservationIgnored public var onBoardActivity: ((UUID) -> Void)?

    /// Not selected, no knowledge base, not named. `false` when the id exists or saving failed.
    @discardableResult
    public func adoptBoard(_ board: Board) -> Bool {
        guard !boards.contains(where: { $0.id == board.id }) else { return false }
        do {
            try boardStore.save(board)
        } catch {
            Trace.line("board adopt not saved \(board.id): \(error.localizedDescription)")
            return false
        }
        boards.append(board)
        Trace.line("board adopted \(board.id) from the cloud name=\"\(board.name)\"")
        return true
    }

    /// The sidebar reads minutes; rapid turns must not rewrite the board file each time.
    static let touchInterval: TimeInterval = 60

    /// Only the person's own turn calls this; opening, agent runs and canvas updates never do.
    public func touch(boardID: UUID, at date: Date = Date()) {
        onBoardActivity?(boardID)
        guard let index = boards.firstIndex(where: { $0.id == boardID }),
              date.timeIntervalSince(boards[index].lastActivity) >= Self.touchInterval
        else { return }
        boards[index].updatedAt = date
        do {
            try boardStore.save(boards[index])
        } catch {
            Trace.line("board touch not saved \(boardID): \(error.localizedDescription)")
        }
    }

    // MARK: - Deleting a board

    /// Order matters: stop live work, purge stores, fix selection. Live work stops first so nothing writes into a deleted history.
    /// No undo: the confirmation sheet names the board and what goes.
    public func deleteBoard(_ board: Board) {
        notifications.resolveAll(boardID: board.id)
        guard let index = boards.firstIndex(where: { $0.id == board.id }) else {
            Trace.line("board delete refused \(board.id) — this manager does not have it")
            return
        }

        // 1. Live work, before any store. The repository's base stays.
        stopLiveWork(on: board, for: "board delete")
        kbScheduler?.unsubscribe(boardID: board.id)

        // 2. The stores.
        purgeBoardArtifacts(boardID: board.id, sessionID: board.sessionID)

        // 3. The sidebar. Removed even when a store failed; a surviving record reappears on relaunch and can be deleted again.
        boards.remove(at: index)
        if selectedSessionID == board.id.uuidString {
            // The newest board, not `boards.first` (the oldest).
            let next = boards.max { $0.createdAt < $1.createdAt }
            selectedSessionID = next?.id.uuidString
        }
    }

    /// Nothing is purged and live work keeps running.
    public func setArchived(_ archived: Bool, board: Board) {
        guard let index = boards.firstIndex(where: { $0.id == board.id }),
              boards[index].isArchived != archived else { return }
        boards[index].archivedAt = archived ? Date() : nil
        do {
            try boardStore.save(boards[index])
        } catch {
            Trace.line("board archive not saved \(board.id): \(error.localizedDescription)")
        }
        if archived, selectedSessionID == board.id.uuidString {
            selectedSessionID = boards.filter { !$0.isArchived }
                .max { $0.createdAt < $1.createdAt }?.id.uuidString
        }
    }

    /// Shared by delete and clear.
    private func stopLiveWork(on board: Board, for action: String) {
        // First, so a cancelled iteration starts no next one.
        iterationLoop?.endLoops(onBoard: board.id)
        AgentRunStore.shared.close(board: board.id)
        workflowRunner?.endWorkflows(onBoard: board.id)
        for run in lookups.runs where run.scope.boardID == board.id && !run.state.isTerminal {
            Trace.line("\(action): cancelling lookup run=\(run.id.uuidString.lowercased())")
            lookups.cancel(run.id)
        }
        if let registry = canvasRegistry {
            if let surface = registry.surface(for: board.id) {
                let count = surface.tearDownIslandHosts()
                Trace.line("\(action): tore down \(count) island host(s)")
            }
            // Also drops the board's summary and narration.
            registry.unregister(board.id)
        }
        if let release = releaseServedPreviews {
            Trace.line("\(action): releasing served previews")
            release(board.id)
        }
        if let end = endConversationForSession {
            Trace.line("\(action): ending any conversation on session \(board.sessionID)")
            end(board.sessionID)
        }
    }

    /// Transcript files stay on disk.
    private func unlinkAgentSession(boardID: UUID) -> String {
        guard let index = boards.firstIndex(where: { $0.id == boardID }) else { return "none" }
        var board = boards[index]
        let had = [board.resumedSession?.id].compactMap { $0 } + (board.sessions?.map(\.id) ?? [])
        guard !had.isEmpty else { return "none" }
        board.resumedSession = nil
        board.sessions = nil
        boards[index] = board
        do {
            try boardStore.save(board)
        } catch {
            append(.failure, "Board not saved — the next question can resume the old agent session",
                   error.localizedDescription)
        }
        Trace.line("board clear agent session unlinked board=\(boardID.uuidString.prefix(8))"
                   + " sessions=\(had.count) transcripts=kept")
        return "unlinked"
    }

    // MARK: - Clearing a board

    /// Keeps name, folder, agent and settings; always drops conversation, islands, Activity and the conversation part of working memory.
    /// With `memory`, also the index, memory files and documents, rebuilt as for a new board. `AppModel.resetBoardState` runs first.
    public func clearBoard(_ board: Board, memory: Bool) {
        guard boards.contains(where: { $0.id == board.id }) else {
            Trace.line("board clear refused \(board.id) — this manager does not have it")
            return
        }

        // 1. Live work, plus the board's headless runs.
        stopLiveWork(on: board, for: "board clear")
        for token in headlessRuns.filter({ $0.value.sessionID == board.sessionID }).map(\.key) {
            cancelHeadlessWork(token: token)
        }
        // Stop the repository map so nothing it started writes again.
        if memory { kbScheduler?.unsubscribe(boardID: board.id) }

        // 2. The stores. Tasks go too, so later runs never link to a pre-clear task.
        let tasks = boardTasks.tasks(boardID: board.id).count
        boardTasks.forget(boardID: board.id)
        var purged = BoardPurge.none
        if let clearLedger {
            do {
                purged = try clearLedger.clear(boardID: board.id, memory: memory)
            } catch {
                append(.failure, "Board not fully cleared",
                       "\(error.localizedDescription) — clear the board again to retry")
            }
        } else {
            Trace.line("board clear: no ledger attached, history left as it was")
        }
        // Chat starts empty and the next run starts a new session; transcript files stay.
        let unlinked = unlinkAgentSession(boardID: board.id)
        let activity = purgeBoardActivity(boardID: board.id)
        let cards = purgeOutcomeCards(sessionID: board.sessionID)
        activityLedger.forget(sessionID: board.sessionID)
        lookups.forget(boardID: board.id)
        // A document read before the clear must not steer the next request.
        DocumentSourceStore.shared.remove(board: board.id)
        SourceRecordStore.shared.remove(board: board.id)
        // Pending working-memory jobs are dropped so nothing from before the clear is written back.
        let panes = BoardPaneStorage.purge(boardID: board.id, from: paneDefaults)
        let heldMemory = workingMemoryPass?.dropHeld(boardID: board.id) ?? 0
        let heldRecords = memory ? (archivist?.dropHeld(boardID: board.id) ?? 0) : 0

        // Without `memory` the record keeps its transcript offsets and job ids, so old runs are not read in again.
        let workingMemoryCleared: (cache: String, l1: String)
        if memory {
            deleteWorkingMemory(boardID: board.id)
            archivist?.removeBoardFiles(boardID: board.id)
            boardIndexProgress[board.id] = nil
            workingMemoryCleared = ("deleted", "deleted")
        } else {
            workingMemoryCleared = clearWorkingMemoryConversation(boardID: board.id)
        }

        // 3. The views, keyed on this, rebuild from the emptied journal.
        boardClearGeneration[board.id, default: 0] += 1
        Trace.line("board cleared board=\(board.id.uuidString) memory=\(memory ? "yes" : "no")"
                   + " working_memory_cache=\(workingMemoryCleared.cache) l1=\(workingMemoryCleared.l1)"
                   + " agent_session=\(unlinked)"
                   + " journal=\(purged.rows) canvas=\(purged.canvasObjects) activity=\(activity) cards=\(cards)"
                   + " tasks=\(tasks) sources=removed panes=\(panes) held_memory_jobs=\(heldMemory)"
                   + " held_record_jobs=\(heldRecords)")

        // 4. With memory, rebuild as a new board.
        if memory {
            startKnowledgeBase(board)
            onBoardMemoryCleared?(board)
        }
    }

    // MARK: - Duplicating a board

    /// Every Canvas-minted id is new in the copy. New session id: cards purge by session.
    /// External continuations are not copied: two boards would write one transcript.
    @discardableResult
    public func duplicateBoard(_ source: Board) -> Board {
        let agent: Board.Agent
        switch source.target {
        case let .headless(sourceAgent, _): agent = sourceAgent
        }
        var board = Board(name: "Copy of " + source.name, cwd: source.cwd,
                          target: .headless(agent: agent, sessionID: UUID()))
        board.keywords = source.keywords
        // Only the continuation stays with the source.
        board.resumedSession = source.resumedSession
        do {
            try boardStore.save(board)
        } catch {
            append(.failure, "Board not saved — it will not survive a relaunch", error.localizedDescription)
        }
        var remap = BoardIDRemap(boardID: source.id, to: board.id)
        if let duplicateLedger {
            do {
                remap = BoardIDRemap(try duplicateLedger.duplicate(boardID: source.id, sessionID: source.sessionID,
                                                                   to: board.id, sessionID: board.sessionID))
            } catch {
                append(.failure, "Board history not copied", error.localizedDescription)
            }
        } else {
            Trace.line("board duplicate: no ledger attached, history not copied")
        }
        copyWorkingMemory(from: source.id, to: board.id, remap: remap)
        copyBoardTasks(from: source.id, to: board.id, remap: remap)
        if let archivist {
            copyMemoryFolder(from: archivist.boardDirectory(boardID: source.id),
                             to: archivist.boardDirectory(boardID: board.id), remap: remap)
        }
        boards.append(board)
        // The copy's run ids are its own.
        if let boardActivity, let runs = try? boardActivity.runs(boardID: board.id) {
            lookups.restore(runs)
        }
        onBoardCreated?(board)
        selectedSessionID = board.id.uuidString
        Trace.line("board duplicated from=\(source.id) to=\(board.id) target=\(board.target.lane)"
                   + " ids=\(remap.uuids.count + remap.names.count)")
        return board
    }

    private func copyBoardTasks(from sourceID: UUID, to boardID: UUID, remap: BoardIDRemap) {
        let source = boardTasks.tasks(boardID: sourceID)
        guard !source.isEmpty else { return }
        var remap = remap
        for task in source { remap.mint(uuidsIn: task.id.uuidString) }
        do {
            let copied = try remap.rewrite(source)
            boardTasks.replaceAll(copied, boardID: boardID)
            Trace.line("board duplicate: \(copied.count) task(s) copied with new ids")
        } catch {
            append(.failure, "Board tasks not copied", error.localizedDescription)
        }
    }

    private func copyWorkingMemory(from sourceID: UUID, to boardID: UUID, remap: BoardIDRemap) {
        do {
            guard let memory = try memoryStore.readMemoryRecord(boardID: sourceID) else { return }
            var copied = try remap.rewrite(memory)
            copied.boardID = boardID
            try memoryStore.writeMemoryRecord(copied, expectedVersion: 0)
        } catch {
            append(.failure, "Board working memory not copied", error.localizedDescription)
        }
    }

    /// Renames files carrying re-minted ids and rewrites ids in text files. Saved sources keep their hashed names.
    private func copyMemoryFolder(from: URL, to: URL, remap: BoardIDRemap) {
        let files = FileManager.default
        guard files.fileExists(atPath: from.path) else { return }
        do {
            try files.copyItem(at: from, to: to)
            let items = (files.enumerator(at: to, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
            // Deepest first, so a folder is renamed after its contents.
            for item in items.sorted(by: { $0.pathComponents.count > $1.pathComponents.count }) {
                if ["md", "json", "txt"].contains(item.pathExtension.lowercased()),
                   let text = try? String(contentsOf: item, encoding: .utf8) {
                    let rewritten = remap.rewrite(text)
                    if rewritten != text { try rewritten.write(to: item, atomically: true, encoding: .utf8) }
                }
                let name = remap.rewrite(item.lastPathComponent)
                if name != item.lastPathComponent {
                    try files.moveItem(at: item, to: item.deletingLastPathComponent().appendingPathComponent(name))
                }
            }
        } catch {
            append(.failure, "Board memory folder not copied", error.localizedDescription)
        }
    }

    public func clearGeneration(for boardID: UUID) -> Int {
        boardClearGeneration[boardID, default: 0]
    }

    /// Board record last: while it exists the board stays deletable. A failed step is logged and the rest continue.
    /// Not purged: the repo folder, agent transcripts and the repository fact store.
    private func purgeBoardArtifacts(boardID: UUID, sessionID: String) {
        var purged = BoardPurge.none
        if let purgeLedger {
            do {
                purged = try purgeLedger.purge(boardID: boardID, sessionID: sessionID)
            } catch {
                append(.failure, "Board history not fully deleted",
                       "\(error.localizedDescription) — delete the board again to retry")
            }
        } else {
            Trace.line("board delete: no ledger attached, history left as it was")
        }

        let activity = purgeBoardActivity(boardID: boardID)
        let cards = purgeOutcomeCards(sessionID: sessionID)

        let hadAlias = sessionAliases[sessionID] != nil
        if hadAlias { setAlias(nil, forSessionID: sessionID) }

        BoardPaneStorage.purge(boardID: boardID, from: paneDefaults)

        // Working memory is keyed by board, so it goes; the session-keyed fact store stays.
        deleteWorkingMemory(boardID: boardID)

        // `~/.canvas-mac/boards/<board>/`.
        archivist?.removeBoardFiles(boardID: boardID)
        DocumentSourceStore.shared.remove(board: boardID)
        SourceRecordStore.shared.remove(board: boardID)

        do {
            try boardStore.delete(id: boardID)
        } catch {
            append(.failure, "Board record not deleted",
                   "\(error.localizedDescription) — it will come back on the next launch")
        }

        Trace.line("board deleted id=\(boardID.uuidString) journal=\(purged.rows)"
                   + " canvas=\(purged.canvasObjects) activity=\(activity)"
                   + " cards=\(cards) aliases=\(hadAlias ? 1 : 0)")
    }

    /// Counted before the purge: `ActivityRecorder.purge` reports nothing back.
    private func purgeBoardActivity(boardID: UUID) -> String {
        guard let boardActivity else { return "none" }
        let runs = boardActivity.runs(boardID: boardID).count
        do {
            try boardActivity.purge(boardID: boardID)
            return "\(runs)"
        } catch {
            append(.failure, "Board activity not deleted", error.localizedDescription)
            return "err"
        }
    }

    private func purgeOutcomeCards(sessionID: String) -> Int {
        do {
            return try outcomeStore.purge(sessionID: sessionID)
        } catch {
            append(.failure, "Board outcome cards not deleted", error.localizedDescription)
            return 0
        }
    }

    /// Authors whose L1 is about the repository, not the conversation. A Clear keeps their disk.
    private static let repositoryL1Authors: Set<String> = [
        BoardMemoryWriter.producedBy, BoardMemoryWriter.emptyFolderProducedBy, KnowledgeBaseScheduler.producedBy,
    ]

    /// Keeps transcript offsets and job ids. A checked save, retried once when another writer saved first.
    private func clearWorkingMemoryConversation(boardID: UUID) -> (cache: String, l1: String) {
        for attempt in 0..<2 {
            do {
                guard let record = try memoryStore.load(boardID: boardID) else { return ("none", "none") }
                let repositoryL1 = record.producedByJob.map { Self.repositoryL1Authors.contains($0) } ?? false
                let clearDisk = !record.disk.isEmpty && !repositoryL1
                let l1 = record.disk.isEmpty ? "empty" : (clearDisk ? "cleared" : "kept-repo")
                let cache = record.cache.isEmpty ? "empty" : "cleared"
                guard !record.cache.isEmpty || clearDisk else { return (cache, l1) }
                let saved = try memoryStore.update(boardID: boardID, expectedVersion: record.version) {
                    $0.cache = []
                    if clearDisk {
                        $0.disk = ""
                        $0.producedByJob = nil
                    }
                    $0.rebuildTranscriptionKeywords()
                }
                Trace.line("working memory conversation cleared board=\(boardID.uuidString.prefix(8))"
                           + " entries=\(record.cache.count) l1=\(l1) l1_chars=\(record.disk.count)"
                           + " v=\(saved.version)")
                return (cache, l1)
            } catch WorkingMemoryStoreError.staleVersion where attempt == 0 {
                continue
            } catch {
                append(.failure, "Board conversation memory not cleared", error.localizedDescription)
                return ("err", "err")
            }
        }
        append(.failure, "Board conversation memory not cleared", "its version moved twice — clear the board again")
        return ("err", "err")
    }

    private func deleteWorkingMemory(boardID: UUID) {
        do {
            try memoryStore.deleteMemory(boardID: boardID)
        } catch {
            append(.failure, "Board working memory not deleted", error.localizedDescription)
        }
    }

    // MARK: - Naming a board

    /// Takes effect from the next conversation.
    public func setKeywords(of board: Board, to keywords: [String]) {
        guard let index = boards.firstIndex(where: { $0.id == board.id }) else { return }
        let stored: [String]? = keywords.isEmpty ? nil : keywords
        guard boards[index].keywords != stored else { return }
        boards[index].keywords = stored
        let updated = boards[index]
        do {
            try boardStore.save(updated)
        } catch {
            append(.failure, "Board not saved — its keywords will not survive a relaunch",
                   error.localizedDescription)
        }
        Trace.line("board \(board.id) keywords set: \(keywords.count)")
    }

    /// An automatic rename never overwrites a name the person typed; the rule lives only here.
    public func rename(board: Board, to newName: String, auto: Bool) {
        guard let index = boards.firstIndex(where: { $0.id == board.id }) else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != boards[index].name else { return }
        guard !auto || boards[index].autoNamed else {
            Trace.line("board rename refused \(board.id) — \"\(boards[index].name)\" is the person's own name")
            return
        }

        let old = boards[index].name
        boards[index].name = trimmed
        // An automatic name may still be replaced; a typed one is the person's.
        boards[index].autoNamed = auto
        if !auto { boards[index].updatedAt = Date() }
        let updated = boards[index]
        do {
            try boardStore.save(updated)
        } catch {
            append(.failure, "Board not saved — it will not survive a relaunch", error.localizedDescription)
        }
        Trace.line("board renamed \(board.id.uuidString) \"\(old)\" -> \"\(trimmed)\" (\(auto ? "auto" : "user"))")
        onBoardActivity?(board.id)
    }

    /// Called by the ledger sink in `VoicePipelineFactory`. A recorded reply (`replied`) triggers the background L1 check.
    public func noteTurnRecorded(scope: ConversationScope, replied: Bool = false) {
        guard let boardID = scope.boardID, boards.contains(where: { $0.id == boardID }) else { return }
        touch(boardID: boardID)
        if replied {
            workingMemoryPass?.turnRecorded(boardID: boardID, sessionID: scope.sessionID)
        }
    }

    /// The journal's one signal that a person's turn reached this board.
    public func userTurnWritten(boardID: UUID) {
        guard let board = boards.first(where: { $0.id == boardID }) else { return }
        considerAutoName(board: board)
    }

    /// Runs on launch, on each user turn and on each dispatch. One try per board at a time, off the main thread.
    public func considerAutoName(board: Board) {
        let boardID = board.id
        guard board.autoNamed, isDefaultName(board),
              (autoNameAttempts[boardID] ?? 0) < Self.maxAutoNameAttempts,
              namingInFlight.insert(boardID).inserted else { return }
        let brief = pendingDispatches(for: board.sessionID).first.map(\.brief)
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        let ledger = conversationLedger
        let scope = ConversationScope.board(id: boardID, sessionID: board.sessionID)
        let namer = boardNamer
        Self.namingQueue.async {
            let material = brief.map { [ConversationMessage(role: .user, text: $0)] }
                ?? Self.substantiveTurns(ledger, scope)
            let name = material.flatMap(namer)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.namingInFlight.remove(boardID)
                // A silent board is not a try; a namer call is.
                guard material != nil else { return }
                self.autoNameAttempts[boardID, default: 0] += 1
                // Dropped here, not in `BoardNamer`, so the next substantive turn can try again.
                guard let name, !BoardNamer.isGenericName(name),
                      let current = self.boards.first(where: { $0.id == boardID }) else { return }
                // The person may have typed a name meanwhile; `rename` refuses to overwrite it.
                self.rename(board: current, to: name, auto: true)
            }
        }
    }

    /// `BoardNamer` uses only the first three user turns.
    private nonisolated static func substantiveTurns(_ ledger: (any ConversationLedger)?,
                                                     _ scope: ConversationScope) -> [ConversationMessage]? {
        guard let turns = try? ledger?.recentTurns(scope, count: 12) else { return nil }
        let substantive = turns.filter { $0.role == .user && BoardNamer.isSubstantiveTurn($0.text) }
        return substantive.isEmpty ? nil : substantive
    }

    /// `autoNamed` stays true after a rename, so it cannot be the guard alone.
    private func isDefaultName(_ board: Board) -> Bool {
        let name = board.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "Board" || BoardFunName.isFunName(name) { return true }

        let folder = (board.cwd as NSString).lastPathComponent
        if !folder.isEmpty {
            if name == folder { return true }
            // `<dirname>-XX` is the placeholder label.
            if name.hasPrefix(folder + "-"), name.count == folder.count + 3 { return true }
        }
        return false
    }

    // MARK: - Renaming a session Canvas did not create

    public func alias(forSessionID id: String) -> String? { sessionAliases[id] }

    /// A blank string is refused, not treated as a clear: select-all-and-return is a slip and the name exists only here.
    public func setAlias(_ alias: String?, forSessionID id: String) {
        if let alias {
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard sessionAliases[id] != trimmed else { return }
            sessionAliases[id] = trimmed
        } else {
            guard sessionAliases[id] != nil else { return }
            sessionAliases.removeValue(forKey: id)
        }
        do {
            try aliasStore.save(sessionAliases)
        } catch {
            append(.failure, "Name not saved — it will not survive a relaunch", error.localizedDescription)
        }
        Trace.line("session alias \(id) -> \(alias ?? "(cleared)")")
    }

    /// A board's own session id moves to that board, not away.
    func replacementSelection(for id: String?) -> String? {
        if let id, let board = boards.first(where: { $0.sessionID == id }) {
            return board.id.uuidString
        }
        return boards.first { !boardsSkippedBySelectionFallback.contains($0.id) }?.id.uuidString
    }

    /// They open only when the person selects them.
    public var boardsSkippedBySelectionFallback: Set<UUID> = []

    /// A board's pinned session is that board's row, never an Archive row too.
    public var archiveSessions: [(sessionID: String, name: String, latest: Date)] {
        let boardSessions = Set(boards.map(\.sessionID))
        return outcomes.archivedSessions.compactMap { archived in
            guard !boardSessions.contains(archived.sessionID) else { return nil }
            return (sessionID: archived.sessionID,
                    name: sessionAliases[archived.sessionID] ?? archived.name,
                    latest: archived.latest)
        }
    }
}
