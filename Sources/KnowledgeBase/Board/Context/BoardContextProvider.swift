import Base
import Foundation

/// Builds one `BoardContext` per board per turn so every reader sees the same record. Files in play
/// are recorded here because `LLMProcessor` keeps its list private.
public final class BoardContextProvider: @unchecked Sendable {

    private struct State {
        var previewSelection: PreviewSelection?
        var projectRoot: String?
        var projectLayout: BoardContext.Fact?
        var turns: [ConversationMessage] = []
        var topic = ConversationTopic()
        var files: [BoardFile] = []
        /// So a file named only by the router's file call still has its text.
        var seenFiles: [String: BoardFile] = [:]
        var recall: [BoardPassage] = []
        var work = RunsSnapshot()
    }

    private let registry: any BoardContextMirrorReading
    private let lock = NSLock()
    private var states: [UUID: State] = [:]

    /// So a drag that ended just before the person spoke is in this turn's changes.
    public var flushNarration: (@Sendable @MainActor (UUID) async -> Void)?
    public var runs: (any RunsReading)?
    /// Called before anything is decided (the app stops an autoplaying walk here). Second value: the turn's operation.
    public var onTurnStarted: (@Sendable (_ boardID: UUID, _ operationID: UUID?) async -> Void)?

    public init(registry: any BoardContextMirrorReading) {
        self.registry = registry
    }

    // MARK: - Turn start

    /// The flush and `onTurnStarted` run on the main actor; the turn waits at most `mainActorWaitLimit` for them.
    public func turnStarted(boardID: UUID, messages: [ConversationMessage], utterance: String?,
                            operationID: UUID? = nil) async {
        let flush = flushNarration
        let started = onTurnStarted
        if flush != nil || started != nil {
            let begun = ContinuousClock.now
            let work = Task {
                if let flush { await flush(boardID) }
                await started?(boardID, operationID)
            }
            let finished = await Self.wait(for: work, atMost: Self.mainActorWaitLimit)
            let ms = Int((ContinuousClock.now - begun) / .milliseconds(1))
            Trace.line("turn start main-actor work took \(ms) ms (bounded=\(!finished))")
        }
        // Each read has a time limit and both run concurrently; a late read is left out.
        let board = String(boardID.uuidString.prefix(8)).lowercased()
        let begun = ContinuousClock.now
        let root = projectRoot(for: boardID)
        let runs = self.runs
        async let layoutRead = Self.read("folder_layout", board: board, priority: .utility) {
            root.flatMap { ProjectDirectoryLayout.read(root: $0) }
        }
        async let workRead = Self.read("runs_snapshot", board: board, priority: .userInitiated) {
            await runs?.snapshot(board: boardID)
        }
        let layout = await layoutRead
        Trace.line("turn start step=folder_layout board=\(board) ms=\(Self.milliseconds(since: begun))"
                   + " outcome=\(layout == nil ? "timed_out" : "read")")
        // A timed-out layout keeps the last one read.
        if case let .some(fresh) = layout { update(boardID) { $0.projectLayout = fresh } }
        let work = await workRead
        Trace.line("turn start step=runs_snapshot board=\(board) ms=\(Self.milliseconds(since: begun))"
                   + " outcome=\(work == nil ? "timed_out" : "read")")
        // A timed-out snapshot passes nil and `record` keeps the last one.
        record(turn: messages, utterance: utterance, work: work ?? nil, for: boardID)
        Trace.line("turn start step=recorded board=\(board) ms=\(Self.milliseconds(since: begun))")
    }

    static let mainActorWaitLimit: Duration = .milliseconds(150)

    static let readLimit: Duration = .seconds(2)

    private static func milliseconds(since begun: ContinuousClock.Instant) -> Int {
        Int((ContinuousClock.now - begun) / .milliseconds(1))
    }

    private enum LimitedRead<T: Sendable>: Sendable {
        case value(T)
        case timedOut
    }

    /// Returns `nil` when the limit came first; `body` keeps running and its late value is dropped.
    private static func read<T: Sendable>(_ piece: String, board: String, priority: TaskPriority,
                                          atMost limit: Duration = readLimit,
                                          _ body: @escaping @Sendable () async -> T) async -> T? {
        let begun = ContinuousClock.now
        let once = ResumeOnce<LimitedRead<T>>()
        Task.detached(priority: priority) {
            let value = await body()
            once.resume(.value(value))
        }
        Task {
            try? await Task.sleep(for: limit)
            once.resume(.timedOut)
        }
        let outcome = await withCheckedContinuation { once.install($0) }
        switch outcome {
        case let .value(value):
            return value
        case .timedOut:
            Trace.line("turn start read timed out piece=\(piece) board=\(board) ms=\(milliseconds(since: begun))")
            return nil
        }
    }

    /// `work` keeps running either way.
    private static func wait(for work: Task<Void, Never>, atMost limit: Duration) async -> Bool {
        let once = ResumeOnce<Bool>()
        Task {
            await work.value
            once.resume(true)
        }
        Task {
            try? await sleepWithoutStalling(for: limit)
            once.resume(false)
        }
        return await withCheckedContinuation { once.install($0) }
    }

    public func record(turn messages: [ConversationMessage], utterance: String?, work: RunsSnapshot? = nil,
                       for boardID: UUID) {
        let mirror = registry.contextMirror(for: boardID)
        let labels = mirror?.snapshot().objects.compactMap(\.label) ?? []
        let spoken = utterance ?? messages.last(where: { $0.role == .user })?.text
        // The topic test reads the reply the person is answering.
        let earlier = Array(messages.dropLast().suffix(2))
        lock.lock()
        var state = states[boardID] ?? State()
        state.turns = messages
        if let work { state.work = work }
        let moved = spoken.map { state.topic.observe($0, recent: earlier, boardLabels: labels) } ?? false
        let topic = state.topic.label
        states[boardID] = state
        lock.unlock()
        if moved { mirror?.topicChanged(to: topic) }
    }

    public func setPreviewSelection(_ selection: PreviewSelection?, for boardID: UUID) {
        update(boardID) { $0.previewSelection = selection }
    }

    public func clearPreviewSelection(islandID: String, for boardID: UUID) {
        update(boardID) { if $0.previewSelection?.islandID == islandID { $0.previewSelection = nil } }
    }

    public func setProjectRoot(_ root: String, for boardID: UUID) {
        update(boardID) { $0.projectRoot = root }
    }

    private func projectRoot(for boardID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return states[boardID]?.projectRoot
    }

    // MARK: - Facts

    public func setFilesInPlay(_ files: [BoardFile], for boardID: UUID) {
        update(boardID) { state in
            for file in files { state.seenFiles[file.sourceID] = file }
            state.files = files
        }
    }

    /// They join `seenFiles` only; `LLMProcessor` decides what is in play.
    public func sawFiles(_ files: [BoardFile], for boardID: UUID) {
        update(boardID) { state in
            for file in files { state.seenFiles[file.sourceID] = file }
        }
    }

    public func setFilesInPlay(ids: [(id: String, path: String, title: String)], for boardID: UUID) {
        update(boardID) { state in
            state.files = ids.map { ref in
                state.seenFiles[ref.id] ?? BoardFile(sourceID: ref.id, path: ref.path, title: ref.title,
                                                     kind: .doc, date: .distantPast, text: "", whole: false)
            }
        }
    }

    public func recalled(_ passages: [BoardPassage], for boardID: UUID) {
        update(boardID) { $0.recall = passages }
    }

    // MARK: - The record

    /// Voice-turn islands are tagged and placed by it.
    public func topic(for boardID: UUID) -> String? {
        lock.lock(); defer { lock.unlock() }
        return states[boardID]?.topic.label
    }

    public func record(for boardID: UUID, now: Date = Date()) -> BoardContext {
        let mirror = registry.contextMirror(for: boardID)
        let snapshot = mirror?.snapshot()
        let editing = mirror?.editingSurfaceID
        // The board's read document rides as a paste when none carries it, so it survives a new call clearing the tray.
        let pastes = PastedItem.withBoardDocument(registry.pastedItems(for: boardID), board: boardID).items
        lock.lock()
        let state = states[boardID] ?? State()
        lock.unlock()
        var record = BoardContextBuilder(sources: .init(
            turns: { state.turns },
            topic: { state.topic.label },
            objects: { snapshot?.objects ?? [] },
            provenance: { snapshot?.provenance ?? [:] },
            editingSurface: { editing },
            changes: { snapshot?.changes.events ?? [] },
            filesInPlay: { state.files },
            recallPassages: { state.recall },
            pastes: { pastes },
            lookups: { state.work.lookups },
            dispatches: { state.work.dispatches }
        )).build(now: now)
        let selected = state.previewSelection.flatMap { selection -> PreviewSelection? in
            guard mirror?.islandInViewID == selection.islandID else {
                clearPreviewSelection(islandID: selection.islandID, for: boardID)
                return nil
            }
            guard let preview = snapshot?.objects.first(where: { $0.id == selection.islandID })?.island?.preview,
                  preview.trust == .local, preview.url.host == selection.pageURL.host,
                  preview.url.port == selection.pageURL.port else { return nil }
            return selection
        }
        // A preview counts only when the person selected or clicked in it; merely in view is not a selection.
        record.facts.previewSelection = selected
        record.facts.projectLayout = state.projectLayout
        return record
    }

    /// `nil` when the board has no island to point at.
    public func cueTable(for boardID: UUID, anchor: TurnAnchor?, whiteboardTurn: Bool = false) -> CueTable? {
        registry.contextMirror(for: boardID)?.cueTable(anchor: anchor, whiteboardTurn: whiteboardTurn)
    }

    public func forget(_ boardID: UUID) {
        lock.lock(); defer { lock.unlock() }
        states[boardID] = nil
    }

    private func update(_ boardID: UUID, _ change: (inout State) -> Void) {
        lock.lock(); defer { lock.unlock() }
        var state = states[boardID] ?? State()
        change(&state)
        states[boardID] = state
    }
}

/// `reload` gets exactly the files in play at turn start, so that call sets the list.
public struct BoardContextObservingRetriever: BoardRetrieving {
    let base: any BoardRetrieving
    let provider: BoardContextProvider
    let boardID: UUID

    public init(base: any BoardRetrieving, provider: BoardContextProvider, boardID: UUID) {
        self.base = base
        self.provider = provider
        self.boardID = boardID
    }

    public func retrieve(query: String) async throws -> [BoardPassage] {
        try await base.retrieve(query: query)
    }

    public func recall(query: String) async throws -> [BoardPassage] {
        let passages = try await base.recall(query: query)
        provider.recalled(passages, for: boardID)
        return passages
    }

    public func files(for passages: [BoardPassage]) async -> [BoardFile] {
        let files = await base.files(for: passages)
        provider.sawFiles(files, for: boardID)
        return files
    }

    public func reload(_ files: [BoardFile]) async -> [String: BoardFile?] {
        let reloaded = await base.reload(files)
        let current = files.compactMap { file -> BoardFile? in
            guard let fresh = reloaded[file.sourceID] else { return file }
            return fresh
        }
        provider.setFilesInPlay(current, for: boardID)
        return reloaded
    }
}
