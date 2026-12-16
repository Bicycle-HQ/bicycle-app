import Base
import Runtime
import KnowledgeBase
import Foundation

public struct ArchivistPlan: Sendable, Equatable {
    public let harness: HarnessID
    public let model: String?
    /// Used when a job names none.
    public let repoPath: String?
    /// `nil` passes no flag.
    public let effort: String?

    public static let knowledgeBaseEffort = VoiceTuningSettings.defaultKnowledgeBaseEffort

    /// Empty is the model's default, which passes no flag.
    public static func effort(setting: String) -> String? {
        let trimmed = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public init(harness: HarnessID, model: String?, repoPath: String?, effort: String? = nil) {
        self.harness = harness
        self.model = model
        self.repoPath = repoPath
        self.effort = effort
    }

    /// Codex for a headless Codex board, Claude for every other board.
    public static func forBoard(_ board: Board?, effort: String? = knowledgeBaseEffort) -> ArchivistPlan? {
        guard let board else { return nil }
        let harness: HarnessID
        if case let .headless(agent, _) = board.target, agent == .codex {
            harness = .codex
        } else {
            harness = .claude
        }
        let model = harness == .codex ? ModelCatalog.Role.memoryManagerCodex : ModelCatalog.Role.memoryManagerClaude
        return ArchivistPlan(harness: harness, model: model, repoPath: board.cwd.isEmpty ? nil : board.cwd,
                             effort: effort)
    }
}

/// After every finished job, a read-only agent writes a cited record of the job and answers to likely
/// follow-ups. Runs beside `WorkingMemoryPass`, never on the voice path; one run per board at a time.
public final class Archivist: @unchecked Sendable {
    public static let jobTimeout: TimeInterval = 600
    public static let conversationTurns = 40

    public enum Cap {
        public static let jobs = 80_000
        public static let trajectory = TrajectoryReader.Limits.archivist.characters
        public static let conversation = 30_000
        public static let memory = 60_000
        public static let existing = 20_000
        /// The project overview, shown whole to a job run up to this.
        public static let overview = 200_000
    }

    /// Writes to stderr only when `CANVAS_TRACE=1`.
    public static let emit: @Sendable (String) -> Void = { line in
        guard Trace.isEnabled else { return }
        FileHandle.standardError.write(Data("\(line)\n".utf8))
    }

    let enabled: @Sendable () -> Bool
    let plan: @Sendable (UUID) async -> ArchivistPlan?
    let documents: any BoardDocumentStore
    let index: BoardRetrievalIndex?
    let memory: (any WorkingMemoryStore)?
    let ledger: (any ConversationLedger)?
    let scope: @Sendable (UUID, String) -> ConversationScope
    let transcriptPath: @Sendable (String, String) -> String?
    let runner: ArchivistRunning
    /// While the agent CLI is not installed or signed in, jobs wait and retry; no other agent stands in.
    let agentAvailable: @Sendable (HarnessID) async -> Bool
    let agentRetryInterval: TimeInterval
    public let directory: URL
    public let reposDirectory: URL
    let sources: SourceKeeper
    let clock: @Sendable () -> Date
    let trace: @Sendable (String) -> Void
    let onIssue: (@Sendable (String) -> Void)?

    /// - Parameters:
    ///   - enabled: read per job; the app passes the RAG switch.
    ///   - index: `nil` keeps files and rows only.
    ///   - ledger: `nil` leaves the conversation section out.
    public init(
        enabled: @escaping @Sendable () -> Bool,
        plan: @escaping @Sendable (UUID) async -> ArchivistPlan?,
        documents: any BoardDocumentStore,
        index: BoardRetrievalIndex?,
        memory: (any WorkingMemoryStore)? = nil,
        ledger: (any ConversationLedger)? = nil,
        scope: @escaping @Sendable (UUID, String) -> ConversationScope = { .board(id: $0, sessionID: $1) },
        transcriptPath: @escaping @Sendable (String, String) -> String? = {
            DispatchActivityMonitor.transcriptPath(sessionID: $0, cwd: $1)
        },
        runner: @escaping ArchivistRunning = ArchivistAgentCLI.run,
        agentAvailable: @escaping @Sendable (HarnessID) async -> Bool = { _ in true },
        agentRetryInterval: TimeInterval = KnowledgeBaseScheduler.defaultAgentRetryInterval,
        directory: URL = SupportDirectories.boardsDirectory,
        reposDirectory: URL? = nil,
        fetchSource: @escaping SourceFetching = LiveSourceFetcher.fetch,
        clock: @escaping @Sendable () -> Date = Date.init,
        trace: @escaping @Sendable (String) -> Void = Archivist.emit,
        onIssue: (@Sendable (String) -> Void)? = nil
    ) {
        self.enabled = enabled
        self.plan = plan
        self.documents = documents
        self.index = index
        self.memory = memory
        self.ledger = ledger
        self.scope = scope
        self.transcriptPath = transcriptPath
        self.runner = runner
        self.agentAvailable = agentAvailable
        self.agentRetryInterval = agentRetryInterval
        self.directory = directory
        // A redirected `directory` (tests) keeps its repos beside it, never in the home.
        self.reposDirectory = reposDirectory ?? (directory.standardizedFileURL == SupportDirectories.boardsDirectory.standardizedFileURL
            ? SupportDirectories.reposDirectory
            : directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + "-repos",
                                                                          isDirectory: true))
        self.sources = SourceKeeper(directory: directory, index: index, fetch: fetchSource, clock: clock, trace: trace)
        self.clock = clock
        self.trace = trace
        self.onIssue = onIssue
    }

    // MARK: - Submitting

    /// Returns at once. A job with no board, or submitted while the archivist is off, is dropped.
    public func submit(_ job: BackgroundJobResult) {
        guard let boardID = job.boardID, enabled() else { return }
        lock.lock()
        if running.contains(boardID) {
            held[boardID, default: []].append(job)
            lock.unlock()
            return
        }
        running.insert(boardID)
        inFlight.enter()
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            await runLoop(boardID: boardID, first: [job])
        }
    }

    /// For tests; the app never waits on the archivist.
    public func drain(timeout: TimeInterval) -> Bool {
        inFlight.wait(timeout: .now() + max(0, timeout)) == .success
    }

    let lock = NSLock()
    private var running: Set<UUID> = []
    private var held: [UUID: [BackgroundJobResult]] = [:]
    let inFlight = DispatchGroup()

    private func runLoop(boardID: UUID, first: [BackgroundJobResult]) async {
        var batch = first
        while true {
            let recorded = Set(((try? documents.boardDocuments(boardID: boardID, kind: .record)) ?? []).map(\.docID))
            batch = batch.filter { !recorded.contains($0.jobID) }
            if !batch.isEmpty { await run(boardID: boardID, jobs: batch) }
            guard let next = takeHeld(boardID: boardID) else { return }
            batch = next
        }
    }

    /// Drops held jobs so no record from before a clear is written into the rebuilt memory. A run already out finishes.
    @discardableResult
    public func dropHeld(boardID: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return held.removeValue(forKey: boardID)?.count ?? 0
    }

    private func takeHeld(boardID: UUID) -> [BackgroundJobResult]? {
        lock.lock(); defer { lock.unlock() }
        if let next = held.removeValue(forKey: boardID), !next.isEmpty { return next }
        running.remove(boardID)
        inFlight.leave()
        return nil
    }

    // MARK: - One run

    /// Sources are kept for every board, with or without a folder, whether or not the record run succeeded.
    private func run(boardID: UUID, jobs: [BackgroundJobResult]) async {
        let plan = await plan(boardID)
        let cwd = jobs.reversed().lazy.compactMap(\.repoPath).first { !$0.isEmpty } ?? plan?.repoPath ?? ""
        // A job recorded while waiting is skipped on resubmit (`runLoop`).
        if let plan, !cwd.isEmpty, !(await agentAvailable(plan.harness)) {
            let agent = KnowledgeBaseRunner.displayName(plan.harness)
            trace("[canvas memory] archivist board=\(boardID.uuidString) jobs=\(jobs.count) wait: \(agent) is not "
                  + "installed or not signed in; tried again in \(Int(agentRetryInterval)) s")
            let interval = agentRetryInterval
            Task.detached(priority: .utility) { [self] in
                try? await Task.sleep(for: .seconds(interval))
                jobs.forEach { submit($0) }
            }
            return
        }
        let citations = await write(boardID: boardID, jobs: jobs, plan: plan, cwd: cwd)
        guard plan != nil else { return }
        await keepSources(boardID: boardID, jobs: jobs, citations: citations, cwd: cwd)
    }

    func keepSources(boardID: UUID, jobs: [BackgroundJobResult], citations: [String], cwd: String) async {
        var memories: [BoardMemory] = []
        var calls: [TrajectoryToolCall] = []
        for job in jobs {
            if case let .lookup(answer) = job.content { memories += answer.memories }
            calls += TrajectoryToolCalls.parse(jsonl: rawTrajectory(of: job, cwd: cwd))
        }
        let references = JobSources.references(memories: memories, citations: citations, toolCalls: calls,
                                               projectPath: cwd.isEmpty ? nil : cwd)
        guard !references.isEmpty else { return }
        let kept = await sources.keep(boardID: boardID, references: references, toolCalls: calls)
        trace("[canvas memory] sources board=\(boardID.uuidString) named=\(references.count) kept=\(kept)")
    }

    /// Returns every citation the run wrote, or nothing when it did not run or failed.
    private func write(boardID: UUID, jobs: [BackgroundJobResult], plan: ArchivistPlan?, cwd: String) async -> [String] {
        let started = clock()
        let jobList = jobs.map(\.jobID).joined(separator: ",")
        func fail(_ reason: String) -> [String] {
            trace("[canvas memory] archivist board=\(boardID.uuidString) job=\(jobList) failed: \(reason)")
            onIssue?("Deep memory not written for \(jobs.count == 1 ? "a job" : "\(jobs.count) jobs"): \(reason)")
            return []
        }

        guard let plan else { return fail("the board no longer exists") }
        guard !cwd.isEmpty else { return fail("the board has no project folder") }

        restoreMissingFiles(boardID: boardID)
        let existing = (try? documents.boardDocuments(boardID: boardID, kind: nil)) ?? []
        let prompt = ArchivistPrompt.job + "\n\n" + inputs(boardID: boardID, jobs: jobs, cwd: cwd, existing: existing)
        let request = ArchivistRunRequest(harness: plan.harness, model: plan.model, cwd: cwd, prompt: prompt,
                                          schema: ArchivistOutput.jobSchemaJSON, timeout: Self.jobTimeout, effort: plan.effort)
        let answer: String
        switch runner(request) {
        case let .success(text): answer = text
        case let .failure(error): return fail(error.localizedDescription)
        }
        let output: ArchivistOutput
        switch ArchivistOutput.parse(answer) {
        case let .success(parsed): output = parsed
        case let .failure(error): return fail(error.localizedDescription)
        }
        let byID = Dictionary(jobs.map { ($0.jobID, $0) }, uniquingKeysWith: { _, last in last })
        let records = output.records.compactMap { record in byID[record.jobID].map { (record, $0) } }
        guard !records.isEmpty else { return fail("the answer has no record for the job") }

        let now = clock()
        var recordCharacters = 0
        for (record, job) in records {
            let markdown = ArchivistMarkdown.record(record, job: job)
            recordCharacters += markdown.count
            save(BoardDocument(boardID: boardID, docID: job.jobID, kind: .record, title: record.title,
                               markdown: markdown, jobID: job.jobID, createdAt: job.finishedAt, updatedAt: now))
        }
        apply(output.updates, boardID: boardID, existing: existing, now: now)
        // The overview is the knowledge base's; its patch run rewrites it, not this run.

        let questions = records.flatMap { $0.0.nextQuestions }
        let took = String(format: "%.1f", clock().timeIntervalSince(started))
        trace("[canvas memory] archivist board=\(boardID.uuidString) job=\(jobList) record=\(recordCharacters) "
              + "questions=\(questions.count) gaps=\(questions.filter(\.gap).count) took=\(took)s")
        return records.flatMap { $0.0.citations.map(\.reference) } + questions.flatMap { $0.citations.map(\.reference) }
    }

    /// An id the board does not have is ignored.
    func apply(_ updates: [ArchivistUpdate], boardID: UUID, existing: [BoardDocument], now: Date) {
        let bySourceID = Dictionary(existing.map { ($0.sourceID, $0) }, uniquingKeysWith: { first, _ in first })
        for update in updates {
            guard var document = bySourceID[update.id] else {
                trace("[canvas memory] archivist board=\(boardID.uuidString) update ignored: no document \(update.id)")
                continue
            }
            if !update.title.isEmpty { document.title = update.title }
            document.markdown = update.markdown
            document.updatedAt = now
            save(document)
        }
    }

    // MARK: - Storage

    /// Row first, then file, then index: the row is the source of truth and repairs a failed file or index write.
    func save(_ document: BoardDocument) {
        do {
            try documents.upsertBoardDocument(document)
        } catch {
            trace("[canvas memory] archivist board=\(document.boardID.uuidString) could not save "
                  + "\(document.sourceID): \(error.localizedDescription)")
            return
        }
        guard let file = fileURL(for: document) else { return }
        writeFile(document.markdown, to: file)
        index?.upsert(document.retrievalSource(file: file))
    }

    /// A record's date is the day its job finished.
    public func fileURL(for document: BoardDocument) -> URL? {
        let board = ownerDirectory(ownerID: document.boardID)
        switch document.kind {
        case .record:
            return board.appendingPathComponent("understanding", isDirectory: true)
                .appendingPathComponent("records", isDirectory: true)
                .appendingPathComponent("\(Self.day(document.createdAt))-\(Self.fileSafe(document.docID)).md")
        case .overview:
            return board.appendingPathComponent(Self.overviewFileName)
        case .subsystem:
            return board.appendingPathComponent(ArchivistLayout.subsystemsFolder, isDirectory: true)
                .appendingPathComponent("\(Self.fileSafe(document.docID)).md")
        case .flow:
            return board.appendingPathComponent(ArchivistLayout.flowsFolder, isDirectory: true)
                .appendingPathComponent("\(Self.fileSafe(document.docID)).md")
        case .page:
            return board.appendingPathComponent(Self.pagesFolder, isDirectory: true)
                .appendingPathComponent(SourceKeeper.fileName(for: document.docID))
        case .session:
            return board.appendingPathComponent(Self.sessionsFolder, isDirectory: true)
                .appendingPathComponent("\(Self.fileSafe(document.docID)).md")
        }
    }

    public static let sessionsFolder = "sessions"

    // MARK: - Resumed sessions

    /// Off while the knowledge base is. Blocking: database and file writes.
    public func saveSession(boardID: UUID, sessionID: String, title: String, markdown: String) {
        guard enabled(), !markdown.isEmpty else { return }
        let now = clock()
        save(BoardDocument(boardID: boardID, docID: sessionID, kind: .session, title: title, markdown: markdown,
                           jobID: nil, createdAt: now, updatedAt: now))
        trace("[canvas memory] session kept board=\(boardID.uuidString) session=\(sessionID) "
              + "chars=\(markdown.count)")
    }

    public static let pagesFolder = "pages"

    // MARK: - Loaded pages

    /// The same URL loaded again replaces the document; an unchanged page writes nothing. The fragment is dropped.
    /// Off while the knowledge base is. Blocking: database and file writes.
    public func savePage(boardID: UUID, url: URL, title: String, text: String) {
        guard enabled() else { return }
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        let address = components?.string ?? url.absoluteString
        let heading = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = heading.isEmpty ? address : heading
        let markdown = "# \(name)\n\n\(address)\n\n\(body)\n"
        let existing = ((try? documents.boardDocuments(boardID: boardID, kind: .page)) ?? [])
            .first { $0.docID == address }
        if let existing, existing.markdown == markdown, existing.title == name { return }
        let now = clock()
        save(BoardDocument(boardID: boardID, docID: address, kind: .page, title: name, markdown: markdown,
                           jobID: nil, createdAt: existing?.createdAt ?? now, updatedAt: now))
        trace("[canvas memory] page kept board=\(boardID.uuidString) url=\(address) chars=\(body.count) "
              + (existing == nil ? "new" : "updated"))
    }

    /// Only the cleanup reads it.
    public static let modulesFolder = ArchivistLayout.modulesFolder

    func remove(boardID: UUID, kind: BoardDocumentKind, docIDs: [String]) {
        guard !docIDs.isEmpty else { return }
        let existing = ((try? documents.boardDocuments(boardID: boardID, kind: kind)) ?? [])
            .filter { docIDs.contains($0.docID) }
        do {
            try documents.removeBoardDocuments(boardID: boardID, kind: kind, docIDs: docIDs)
        } catch {
            trace("[canvas memory] archivist board=\(boardID.uuidString) could not remove \(kind.rawValue) "
                  + "documents: \(error.localizedDescription)")
            return
        }
        for document in existing {
            if let file = fileURL(for: document) { try? FileManager.default.removeItem(at: file) }
        }
        index?.submit(.remove(boardID: boardID, sourceIDs: existing.map(\.sourceID)))
    }

    public func boardDirectory(boardID: UUID) -> URL {
        directory.appendingPathComponent(boardID.uuidString, isDirectory: true)
    }

    /// A registered repo base or overlay owner resolves to its `repos/` folder, any other ID to `boardDirectory`.
    public func ownerDirectory(ownerID: UUID) -> URL {
        RepoKnowledgeBase.registeredFolder(ownerID: ownerID, in: reposDirectory)
            ?? boardDirectory(boardID: ownerID)
    }

    /// A run already out is not stopped. Returns whether a folder was removed.
    @discardableResult
    public func removeBoardFiles(boardID: UUID) -> Bool {
        lock.lock()
        held[boardID] = nil
        lock.unlock()
        // A repo's base and overlays are never removed with a board (§5).
        if let repoFolder = RepoKnowledgeBase.registeredFolder(ownerID: boardID, in: reposDirectory) {
            trace("[canvas memory] archivist owner=\(boardID.uuidString) is under repos/, not removed: "
                  + repoFolder.path)
            return false
        }
        let folder = boardDirectory(boardID: boardID)
        guard FileManager.default.fileExists(atPath: folder.path) else { return false }
        do {
            try FileManager.default.removeItem(at: folder)
            return true
        } catch {
            trace("[canvas memory] archivist could not remove \(folder.path): \(error.localizedDescription)")
            return false
        }
    }

    func restoreMissingFiles(boardID: UUID) {
        for document in (try? documents.boardDocuments(boardID: boardID, kind: nil)) ?? [] {
            guard let file = fileURL(for: document) else { continue }
            if !FileManager.default.fileExists(atPath: file.path) { writeFile(document.markdown, to: file) }
        }
    }

    func writeFile(_ text: String, to file: URL) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            trace("[canvas memory] archivist could not write \(file.path): \(error.localizedDescription)")
        }
    }

    static func fileSafe(_ name: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let mapped = String(name.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return mapped.isEmpty ? "untitled" : String(mapped.prefix(120))
    }

    static func day(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    // MARK: - Inputs

    func inputs(boardID: UUID, jobs: [BackgroundJobResult], cwd: String, existing: [BoardDocument]) -> String {
        var sections: [(String, String)] = []

        var jobParts: [String] = []
        var trajectoryBudget = Cap.trajectory
        for job in jobs.reversed() {
            var lines = ["## Job \(job.jobID), \(job.kind.rawValue), finished \(ArchivistMarkdown.timestamp(job.finishedAt))"]
            lines.append(MemoryManagerInputs.jobText(job))
            if case let .lookup(answer) = job.content, !answer.memories.isEmpty {
                lines.append("Findings the agent saved:")
                lines += answer.memories.map { memory in
                    let locator = memory.locator.isEmpty ? "" : ", \(memory.locator)"
                    return "- \(memory.title) (\(memory.source)\(locator)): \(memory.text)"
                }
            }
            let history = trajectory(of: job, cwd: cwd)
            if !history.isEmpty, trajectoryBudget > 0 {
                let kept = MemoryManagerInputs.keepingNewest(history, cap: trajectoryBudget)
                trajectoryBudget -= kept.count
                lines.append("What the agent did (its session, oldest first):\n\(kept)")
            }
            jobParts.insert(lines.joined(separator: "\n"), at: 0)
        }
        sections.append(("FINISHED JOBS", MemoryManagerInputs.keepingNewest(
            jobParts.joined(separator: "\n\n"), cap: Cap.jobs + Cap.trajectory)))

        let conversation = conversationText(boardID: boardID, sessionID: jobs.last?.sessionID ?? "")
        if !conversation.isEmpty {
            sections.append(("VOICE CONVERSATION", MemoryManagerInputs.keepingNewest(conversation, cap: Cap.conversation)))
        }
        if let rendered = (try? memory?.readMemoryRecord(boardID: boardID))?.render(), !rendered.isEmpty {
            sections.append(("CURRENT KNOWLEDGE BASE (L1)", MemoryManagerInputs.keepingStart(rendered, cap: Cap.memory)))
        }
        let listed = existing.filter { $0.kind == .record }
        let existingText = listed.isEmpty
            ? "None yet."
            : listed.map { "- \($0.sourceID) — \($0.title)" }.joined(separator: "\n")
        sections.append(("EXISTING RECORDS ON THIS BOARD",
                         MemoryManagerInputs.keepingNewest(existingText, cap: Cap.existing)))
        // The repository's overview (overlay's, else base's); a board's own older copy comes first.
        let overview = existing.first { $0.kind == .overview }?.markdown
            ?? RepoKnowledgeBase.knowledgeOwners(folder: cwd, in: reposDirectory).lazy.compactMap { [documents] owner in
                (try? documents.boardDocuments(boardID: owner, kind: .overview))?.first?.markdown
            }.first ?? ""
        sections.append(("PROJECT OVERVIEW (\(Self.overviewFileName))",
                         overview.isEmpty ? "None yet." : MemoryManagerInputs.keepingStart(overview, cap: Cap.overview)))
        sections.append(("PROJECT FOLDER", cwd))
        return sections.map { "# \($0.0)\n\($0.1)" }.joined(separator: "\n\n")
    }

    private func conversationText(boardID: UUID, sessionID: String) -> String {
        guard let ledger else { return "" }
        let scope = scope(boardID, sessionID)
        let summary = (try? ledger.latestSummary(scope))?.text
        let turns = (try? ledger.recentTurns(scope, count: Self.conversationTurns)) ?? []
        return MemoryManagerInputs.conversationText(summary: summary, turns: turns)
    }

    /// A Codex job has no transcript; its digest carries the work-tree diff instead.
    func trajectory(of job: BackgroundJobResult, cwd: String) -> String {
        switch job.content {
        case let .dispatch(_, window):
            guard let window else { return "" }
            return (try? TrajectoryReader.read(window: window, limits: .archivist)) ?? ""
        case let .lookup(answer):
            let session = answer.sessionID.flatMap { $0.isEmpty ? nil : $0 } ?? job.sessionID
            guard let path = transcriptPath(session, job.repoPath ?? cwd) else { return "" }
            return Self.transcriptTail(path: path)
        case .typed:
            return ""
        }
    }

    /// At most 8 MB.
    func rawTrajectory(of job: BackgroundJobResult, cwd: String) -> String {
        let limit: UInt64 = 8 << 20
        switch job.content {
        case let .dispatch(_, window):
            guard let window, window.endOffset > window.startOffset else { return "" }
            let start = max(window.startOffset, window.endOffset > limit ? window.endOffset - limit : 0)
            return Self.read(path: window.transcriptPath, from: start, to: window.endOffset)
        case let .lookup(answer):
            let session = answer.sessionID.flatMap { $0.isEmpty ? nil : $0 } ?? job.sessionID
            guard let path = transcriptPath(session, job.repoPath ?? cwd),
                  let size = (try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? UInt64
            else { return "" }
            return Self.read(path: path, from: size > limit ? size - limit : 0, to: size)
        case .typed:
            return ""
        }
    }

    static func read(path: String, from start: UInt64, to end: UInt64) -> String {
        guard end > start, let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(end - start)) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func transcriptTail(path: String, maxBytes: UInt64 = 2 << 20) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return "" }
        let start = size > maxBytes ? size - maxBytes : 0
        guard (try? handle.seek(toOffset: start)) != nil, var data = try? handle.readToEnd() else { return "" }
        if start > 0, let newline = data.firstIndex(of: UInt8(ascii: "\n")) {
            data = data[data.index(after: newline)...]
        }
        var text = TrajectoryReader.flatten(jsonl: String(decoding: data, as: UTF8.self), rootUUID: "",
                                            headTruncated: true, limits: .archivist)
        // `flatten`'s truncation note describes a head read, not a tail read.
        if text.hasPrefix("["), let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return text
    }
}
