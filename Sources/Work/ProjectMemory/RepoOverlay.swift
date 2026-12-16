import Base
import Foundation
import Runtime
import KnowledgeBase
import TelemetryKit

/// The overlay's documents shadow the base's of the same kind and slug; `removed` hides base documents.
/// Older files also held `modules` and `producers`; decoding ignores them.
public struct RepoOverlay: Codable, Sendable, Equatable {
    public static let fileName = "overlay.json"

    /// The worktree's git dir (`RepoIdentity.worktreeKey`).
    public var worktreeKey: String
    public var branch: String?
    public var head: String?
    public var baseCommit: String?
    /// Path → SHA-256 ("" for a deleted file). The same files and base commit again mean no run.
    public var files: [String: String]?
    public var removed: KnowledgeBaseAnswer.Removed?
    public var documents: [String]?
    public var producer: KnowledgeBaseProducer?
    /// Saved or not; for the debounce.
    public var lastRunAt: Date?
    /// Nil when the last overlay run saved.
    public var failed: String?
    /// The last scan's stamps, so the next scan reads only files that moved.
    public var stamps: [String: FileStamp]?

    public init(worktreeKey: String, branch: String? = nil, head: String? = nil, baseCommit: String? = nil) {
        self.worktreeKey = worktreeKey
        self.branch = branch
        self.head = head
        self.baseCommit = baseCommit
    }

    public static func url(repoID: String, worktreeID: String,
                           in repos: URL = SupportDirectories.reposDirectory) -> URL {
        RepoKnowledgeBase.overlayDirectory(repoID: repoID, worktreeID: worktreeID, in: repos)
            .appendingPathComponent(fileName)
    }

    public static func read(repoID: String, worktreeID: String,
                            in repos: URL = SupportDirectories.reposDirectory) -> RepoOverlay? {
        read(directory: RepoKnowledgeBase.overlayDirectory(repoID: repoID, worktreeID: worktreeID, in: repos))
    }

    public static func read(directory: URL) -> RepoOverlay? {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RepoOverlay.self, from: data)
    }

    public static func write(_ overlay: RepoOverlay, repoID: String, worktreeID: String,
                             in repos: URL = SupportDirectories.reposDirectory) throws {
        let url = url(repoID: repoID, worktreeID: worktreeID, in: repos)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(overlay).write(to: url, options: .atomic)
    }

    public static func shadow(base: [BoardDocument], overlay: [BoardDocument],
                              removed: KnowledgeBaseAnswer.Removed? = nil) -> [BoardDocument] {
        let shadowed = Set(overlay.map { "\($0.kind.rawValue)/\($0.docID)" })
        let gone = Set((removed?.subsystems ?? []).map { "\(BoardDocumentKind.subsystem.rawValue)/\($0)" }
            + (removed?.flows ?? []).map { "\(BoardDocumentKind.flow.rawValue)/\($0)" })
        let kept = base.filter {
            let key = "\($0.kind.rawValue)/\($0.docID)"
            return !shadowed.contains(key) && !gone.contains(key)
        }
        return (overlay + kept).sorted { $0.docID < $1.docID }
    }

    /// Empty for a folder with no overlay.
    public static func hiddenSourceIDs(folder: String,
                                       in repos: URL = SupportDirectories.reposDirectory) -> Set<String> {
        let identity = RepoIdentity.resolve(folder: folder)
        guard let worktreeID = identity.worktreeID,
              let removed = read(repoID: identity.repoID, worktreeID: worktreeID, in: repos)?.removed else { return [] }
        let subsystems = removed.subsystems.map { "\(BoardDocumentKind.subsystem.rawValue):\($0)" }
        let flows = removed.flows.map { "\(BoardDocumentKind.flow.rawValue):\($0)" }
        return Set(subsystems + flows)
    }

    /// Tracked changes from git, untracked listed files by size: weighing a change reads no file.
    static func changedBytes(worktree: String, baseCommit: String, listed: [String: FileStamp]) -> [String: Int] {
        var bytes = KnowledgeBaseDecision.changedBytes(root: worktree, diffArguments: [baseCommit]) ?? [:]
        let untracked = Shell.run(Shell.git, ["-C", worktree, "ls-files", "--others", "--exclude-standard"])
        if untracked.status == 0 {
            for path in String(decoding: untracked.stdout, as: UTF8.self).split(separator: "\n").map(String.init) {
                guard let stamp = listed[path] else { continue }
                bytes[path, default: 0] += max(1, stamp.size)
            }
        }
        return bytes
    }

    static func liveWorktreeKeys(repoPath: String) -> Set<String>? {
        let list = Shell.run(Shell.git, ["-C", repoPath, "worktree", "list", "--porcelain"])
        guard list.status == 0 else { return nil }
        var keys: Set<String> = []
        for line in String(decoding: list.stdout, as: UTF8.self).components(separatedBy: "\n")
            where line.hasPrefix("worktree ") {
            let path = String(line.dropFirst("worktree ".count))
            guard FileManager.default.fileExists(atPath: path),
                  let key = RepoIdentity.resolve(folder: path).worktreeKey else { continue }
            keys.insert(key)
        }
        return keys
    }
}

extension KnowledgeBaseScheduler {

    /// While pending, the board answers from the base and says only that indexing is in progress.
    public func overlayPending(boardID: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if overlayRequested.contains(boardID) { return true }
        guard let owner = boardOverlays[boardID] else { return false }
        return overlayRunning.contains(owner)
    }

    func markOverlayRequested(_ boardID: UUID) {
        lock.lock(); overlayRequested.insert(boardID); lock.unlock()
    }

    /// False when a re-check is already scheduled.
    func markOverlayTimer(_ owner: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return overlayTimers.insert(owner).inserted
    }

    func requestOverlay(_ boardID: UUID) {
        lock.lock(); overlayRequested.insert(boardID); lock.unlock()
    }

    /// Base notes only: the summary is shared by every board on the repository; overlays reach a board through retrieval.
    func summaryNotes(owner: UUID, base: [BoardDocument]) -> [BoardDocument] {
        RepoOverlay.shadow(base: base, overlay: [])
    }

    /// Called on app launch and on board open.
    public func pruneOverlays(repoPath: String) {
        let identity = RepoIdentity.resolve(folder: repoPath)
        guard identity.isGit, let live = RepoOverlay.liveWorktreeKeys(repoPath: repoPath) else { return }
        let folder = RepoKnowledgeBase.repoDirectory(repoID: identity.repoID, in: repos)
            .appendingPathComponent("overlays", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for worktreeID in names {
            guard let overlay = RepoOverlay.read(repoID: identity.repoID, worktreeID: worktreeID, in: repos),
                  !live.contains(overlay.worktreeKey) else { continue }
            let owner = RepoKnowledgeBase.overlayOwnerID(repoID: identity.repoID, worktreeID: worktreeID, in: repos)
            let held = (try? archivist.documents.boardDocuments(boardID: owner, kind: nil)) ?? []
            let notes = held.map(\.docID)
            for kind in Set(held.map(\.kind)) {
                archivist.remove(boardID: owner, kind: kind, docIDs: held.filter { $0.kind == kind }.map(\.docID))
            }
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(worktreeID, isDirectory: true))
            trace("[canvas memory] repo overlay pruned repo=\(identity.repoID) worktree=\(worktreeID) "
                  + "notes=\(notes.count)")
        }
    }

    func overlaysAfterBase(_ owner: UUID) {
        lock.lock()
        let boards = (subscribers[owner] ?? []).compactMap { board in boardFolders[board].map { (board, $0) } }
        lock.unlock()
        for (board, folder) in boards.sorted(by: { $0.0.uuidString < $1.0.uuidString }) {
            startOverlay(boardID: board, repoPath: folder, trigger: "base.refreshed")
        }
    }

    /// One run per overlay owner at a time; a request while one is out runs once more after it. Returns at once.
    func startOverlay(boardID: UUID, repoPath: String, trigger: String) {
        inFlight.enter()
        Self.io.async { [self] in
            let identity = RepoIdentity.resolve(folder: repoPath)
            guard identity.isGit, let worktreeID = identity.worktreeID else {
                lock.lock(); overlayRequested.remove(boardID); lock.unlock()
                inFlight.leave()
                return
            }
            let owner = RepoKnowledgeBase.overlayOwnerID(repoID: identity.repoID, worktreeID: worktreeID, in: repos)
            let request = Request(boardID: boardID, repoPath: repoPath)
            lock.lock()
            // From here the overlay's run-lock says whether it is pending.
            overlayRequested.remove(boardID)
            boardOverlays[boardID] = owner
            if overlayRunning.contains(owner) {
                overlayAgain[owner] = request
                lock.unlock()
                inFlight.leave()
                return
            }
            overlayRunning.insert(owner)
            lock.unlock()
            pruneOverlays(repoPath: repoPath)
            Task.detached(priority: .utility) { [self] in
                var request = request
                var trigger = trigger
                while true {
                    await runOverlay(owner: owner, identity: identity, request: request, trigger: trigger)
                    if let next = takeOverlayAgain(owner) {
                        request = next
                        trigger = "head.moved"
                        continue
                    }
                    inFlight.leave()
                    return
                }
            }
        }
    }

    private func takeOverlayAgain(_ owner: UUID) -> Request? {
        lock.lock(); defer { lock.unlock() }
        if let next = overlayAgain.removeValue(forKey: owner) { return next }
        overlayRunning.remove(owner)
        return nil
    }

    private func runOverlay(owner: UUID, identity: RepoIdentity, request: Request, trigger: String) async {
        let started = Date()
        let generation = self.generation(owner)
        let worktree = request.repoPath
        let repoID = identity.repoID
        guard let worktreeID = identity.worktreeID else { return }
        let board = owner.uuidString
        // §4a: the worktree's git must be still.
        let now = self.now()
        switch settle(worktree, now) {
        case .settled: break
        case .busy, .moving:
            var delay = GitSettle.window
            var reason = "git.operation"
            if case let .moving(since) = settle(worktree, now) {
                delay = max(1, since.addingTimeInterval(GitSettle.window).timeIntervalSince(now))
                reason = "head.unsettled"
            }
            knowledgeBaseLog.run(repoID: repoID, worktreeID: worktreeID, boardID: request.boardID)
                .write(.refreshDeferred(reason: reason))
            // Pending until it runs, or the board is cleared or deleted (which drops the request).
            markOverlayRequested(request.boardID)
            after(delay) { [self] in
                lock.lock()
                let wanted = overlayRequested.contains(request.boardID)
                lock.unlock()
                guard wanted else { return }
                startOverlay(boardID: request.boardID, repoPath: worktree, trigger: trigger)
            }
            return
        }
        let baseOwner = RepoKnowledgeBase.baseOwnerID(repoID: repoID, in: repos)
        let overlayDirectory = RepoKnowledgeBase.overlayDirectory(repoID: repoID, worktreeID: worktreeID, in: repos)

        // The base must be complete first; its end re-checks the overlay.
        struct Found: Sendable {
            let base: KnowledgeBaseState
            let baseCommit: String
            let existing: RepoOverlay?
            let changes: KnowledgeBaseChanges
            let changeBytes: [String: Int]
            let stamps: [String: FileStamp]
            let hashes: [String: String]
            let codeHashes: [String: String]
            let changedHashes: [String: String]
            let dropped: Int
            let documentsOnly: Bool
        }
        let found: Found? = await offPool { [self] in
            guard let base = loadKBState(owner: baseOwner), let baseCommit = base.head, base.failed == nil,
                  !base.pending, !base.files.isEmpty else { return nil }
            let root = URL(fileURLWithPath: worktree).standardizedFileURL
            let existing = RepoOverlay.read(repoID: repoID, worktreeID: worktreeID, in: repos)
            let listed = KnowledgeBaseState.listedPaths(repoPath: worktree)
            let listedSet = Set(listed.code + listed.documents)
            let stamps = KnowledgeBaseState.stamps(listed.code + listed.documents, root: root,
                                                   reusing: existing?.stamps ?? [:])
            let hashes = stamps.mapValues(\.hash)
            let changeBytes = RepoOverlay.changedBytes(worktree: worktree, baseCommit: baseCommit, listed: stamps)
                .filter { listedSet.contains($0.key) || base.files[$0.key] != nil }
            let ranked = changeBytes.sorted { a, b in a.value != b.value ? a.value > b.value : a.key < b.key }
            let kept = ranked.prefix(KnowledgeBaseDecision.overlayFileCap).map(\.key)
            var added: [String] = [], modified: [String] = [], deleted: [String] = []
            for path in kept {
                if !listedSet.contains(path) { deleted.append(path) }
                else if base.files[path] == nil { added.append(path) }
                else { modified.append(path) }
            }
            let codeSet = Set(listed.code)
            var changedHashes: [String: String] = [:]
            for path in kept { changedHashes[path] = hashes[path] ?? "" }
            return Found(base: base, baseCommit: baseCommit,
                         existing: existing,
                         changes: KnowledgeBaseChanges(added: added, modified: modified, deleted: deleted),
                         changeBytes: changeBytes, stamps: stamps, hashes: hashes, codeHashes: hashes.filter { codeSet.contains($0.key) },
                         changedHashes: changedHashes, dropped: ranked.count - kept.count,
                         documentsOnly: listed.code.isEmpty)
        }
        guard let found else {
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) waits: the base is not complete")
            return
        }
        let branch = String(decoding: Shell.run(Shell.git, ["-C", worktree, "symbolic-ref", "--short", "-q",
                                                                  "HEAD"]).stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var overlay = found.existing ?? RepoOverlay(worktreeKey: identity.worktreeKey ?? worktree)
        overlay.worktreeKey = identity.worktreeKey ?? worktree
        overlay.branch = branch.isEmpty ? nil : branch
        overlay.head = Self.head(repoPath: worktree)
        overlay.stamps = found.stamps
        @Sendable func saveOverlay(_ value: RepoOverlay) {
            whileCurrent(owner, generation) {
                do {
                    try RepoOverlay.write(value, repoID: repoID, worktreeID: worktreeID, in: repos)
                } catch {
                    trace("[canvas memory] kb overlay could not save overlay.json: \(error.localizedDescription)")
                }
            }
        }

        /// A run that stops early still keeps this scan's stamps.
        func keepStamps() async {
            let value = overlay
            if value != found.existing { _ = await offPool { saveOverlay(value) } }
        }

        // Nothing changed since the last overlay run: no run.
        let unchanged = found.existing.map {
            $0.baseCommit == found.baseCommit && ($0.files ?? [:]) == found.changedHashes && $0.failed == nil
                && ($0.producer?.promptVersion == KnowledgeBasePrompt.version || found.changedHashes.isEmpty)
        } ?? found.changedHashes.isEmpty
        if unchanged {
            await keepStamps()
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) skipped: no change since the "
                  + "last overlay run")
            return
        }
        // The worktree matches the base: the overlay empties.
        if found.changes.isEmpty {
            _ = await offPool { [self] in
                whileCurrent(owner, generation) {
                    let held = (try? archivist.documents.boardDocuments(boardID: owner, kind: nil)) ?? []
                    for kind in Set(held.map(\.kind)) {
                        archivist.remove(boardID: owner, kind: kind,
                                         docIDs: held.filter { $0.kind == kind }.map(\.docID))
                    }
                }
            }
            overlay.baseCommit = found.baseCommit
            overlay.files = [:]
            overlay.removed = nil
            overlay.documents = []
            overlay.failed = nil
            saveOverlay(overlay)
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) cleared: no listed file differs "
                  + "from the base")
            return
        }
        // Plan §9.5: at most one overlay patch per `overlayRunInterval`.
        if let last = found.existing?.lastRunAt {
            let wait = last.addingTimeInterval(overlayRunInterval).timeIntervalSince(self.now())
            if wait > 0 {
                await keepStamps()
                let schedule = markOverlayTimer(owner)
                // Pending through the debounce, so the voice says indexing is in progress.
                markOverlayRequested(request.boardID)
                trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) deferred: overlay ran "
                      + "\(Int(overlayRunInterval - wait))s ago")
                if schedule {
                    knowledgeBaseLog.run(repoID: repoID, worktreeID: worktreeID, boardID: request.boardID)
                        .write(.refreshDeferred(reason: "debounce"))
                    after(wait) { [self] in
                        lock.lock()
                        overlayTimers.remove(owner)
                        // One run serves every board on this worktree that still waits.
                        let waiting = overlayRequested.filter { boardOverlays[$0] == owner }
                        let wanted = boardOverlays[request.boardID] == owner
                            || overlayRequested.contains(request.boardID)
                        let target = wanted ? request.boardID : waiting.sorted { $0.uuidString < $1.uuidString }.first
                        for other in waiting where other != target { overlayRequested.remove(other) }
                        let folder = target.flatMap { boardFolders[$0] } ?? worktree
                        lock.unlock()
                        guard let target else { return }
                        startOverlay(boardID: target, repoPath: folder, trigger: "overlay.debounced")
                    }
                }
                return
            }
        }

        guard let plan = await knowledgeBaseModel(repoID: repoID, boardID: request.boardID) else {
            knowledgeBaseLog.run(repoID: repoID, worktreeID: worktreeID, boardID: request.boardID)
                .write(.refreshDeferred(reason: "agent.unavailable"))
            Trace.line("kb overlay owner=\(board) worktree=\(worktreeID) deferred reason=agent.unavailable: "
                       + "no knowledge base model for the board")
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) deferred: no usable agent")
            return
        }
        guard KnowledgeBasePlan.harnesses.contains(plan.harness), await agentAvailable(plan.harness) else {
            let why = KnowledgeBasePlan.harnesses.contains(plan.harness)
                ? "\(plan.harness.rawValue) is not installed, not signed in, or its sign-in probe gave no answer; "
                    + "see the kb agent check line"
                : "\(plan.harness.rawValue) cannot run knowledge base jobs"
            Trace.line("kb overlay owner=\(board) worktree=\(worktreeID) deferred reason=agent.unavailable: \(why)")
            knowledgeBaseLog.run(repoID: repoID, worktreeID: worktreeID, boardID: request.boardID)
                .write(.refreshDeferred(reason: "agent.unavailable"))
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) deferred: no usable agent")
            return
        }
        let producer = KnowledgeBaseProducer(harness: plan.harness.rawValue, model: plan.model, effort: plan.effort,
                                             route: "cli", promptVersion: KnowledgeBasePrompt.version)

        // One knowledge base run at a time across the app.
        await runGate.acquire()
        defer { runGate.release() }
        guard self.generation(owner) == generation else { return }
        let log = RunLog(knowledgeBaseLog.run(repoID: repoID, worktreeID: worktreeID, boardID: request.boardID))

        // The graph: the base's copied in, then brought up to the worktree.
        let root = URL(fileURLWithPath: worktree).standardizedFileURL
        var graphPath: String?
        if !found.documentsOnly {
            let baseGraph = graphURL(boardID: baseOwner)
            let graph = graphURL(boardID: owner)
            _ = await offPool {
                let fm = FileManager.default
                try? fm.createDirectory(at: graph.deletingLastPathComponent(), withIntermediateDirectories: true)
                for suffix in ["", "-wal", "-shm"] {
                    let target = URL(fileURLWithPath: graph.path + suffix)
                    try? fm.removeItem(at: target)
                    let source = URL(fileURLWithPath: baseGraph.path + suffix)
                    if suffix != "-shm", fm.fileExists(atPath: source.path) { try? fm.copyItem(at: source, to: target) }
                }
            }
            guard await updateCodeGraph(boardID: owner, root: root, hashes: found.codeHashes,
                                        generation: generation, log: log) else { return }
            if FileManager.default.fileExists(atPath: graph.path) { graphPath = graph.path }
        }

        let graphFile = graphPath
        let made: (input: KnowledgeBasePatchInput?, reason: String?) = await offPool { [self] in
            makePatchInput(repoID: repoID, root: worktree, changes: found.changes, changeBytes: found.changeBytes,
                           from: nil, to: nil, citations: found.base.citations,
                           known: Set(found.hashes.keys).union(found.base.files.keys), graphPath: graphFile,
                           documentsOnly: found.documentsOnly, allowWide: true)
        }
        guard let patch = made.input else {
            trace("[canvas memory] kb overlay owner=\(board) worktree=\(worktreeID) skipped: \(made.reason ?? "?")")
            return
        }
        var targets = [""]
        if let buildTargets, !found.documentsOnly {
            let paths = Array(found.codeHashes.keys).sorted()
            targets = await offPool { buildTargets(root, paths) }
        }
        log.start(trigger: trigger, scope: "overlay", mode: KnowledgeBaseRunMode.patch.rawValue, producer: producer)
        trace("[canvas memory] kb.run.start owner=\(board) repo=\(repoID) scope=overlay worktree=\(worktreeID) "
              + "harness=\(plan.harness.rawValue) model=\(plan.model ?? "default") mode=patch trigger=\(trigger) "
              + "changed=\(found.changes.count) (added=\(found.changes.added.count) "
              + "modified=\(found.changes.modified.count) deleted=\(found.changes.deleted.count)) "
              + "beyondCap=\(found.dropped) affected=\(patch.affectedDocuments.count)/\(patch.documents.count) "
              + "neighbours=\(patch.neighbours.count) uncited=\(patch.uncited?.count ?? 0) "
              + "base=\(found.baseCommit) path=\(worktree)")

        guard let token = token(boardID: owner, generation: generation) else { return }
        defer { release(token, boardID: owner) }
        let runRequest = KnowledgeBaseRunRequest(
            harness: plan.harness, mode: .patch, model: plan.model, effort: plan.effort, repo: root.path,
            graphDatabase: graphPath, targets: targets, patch: patch, boardID: request.boardID,
            cancellation: token, tracePath: overlayDirectory.appendingPathComponent("kb-last-run.jsonl"))
        let run = kbRunner
        let result: KnowledgeBaseRunResult = await offPool { run(runRequest) }
        let stats = result.stats

        // Save under the overlay owner; never the L1.
        var written = 0
        var removedFiles = 0
        var failure: String? = result.answer == nil ? result.outcome.line : nil
        if var answer = result.answer {
            let trimmed = answer.overview.droppingNumberOnlyChanges(current: patch.currentOverview)
            answer.overview = trimmed.overview
            if !trimmed.dropped.isEmpty {
                trace("[canvas memory] kb overlay owner=\(board) kept overview sections whose only change was line "
                      + "numbers: \(trimmed.dropped.joined(separator: ", "))")
            }
            let writer = KnowledgeBaseWriter(archivist: archivist, clock: self.now)
            let answer = answer
            let target = KnowledgeBaseWriter.OverlayTarget(ownerID: owner, ownerDirectory: overlayDirectory,
                                                            baseOverview: patch.currentOverview)
            let saving: SaveOutcome = await offPool { [self] in
                var outcome = SaveOutcome.cancelled
                whileCurrent(owner, generation) {
                    do {
                        outcome = .saved(try writer.write(answer, mode: .patch, repoID: repoID, overlay: target))
                    } catch {
                        outcome = .failed(error.localizedDescription)
                    }
                }
                return outcome
            }
            switch saving {
            case .cancelled:
                return
            case let .saved(value):
                written = value.written.count
                removedFiles = value.removed.count
                overlay.documents = value.citations.keys.sorted()
                let removed = KnowledgeBaseAnswer.Removed(
                    subsystems: answer.removed.subsystems.map(KnowledgeBaseAnswer.normalizeSlug).sorted(),
                    flows: answer.removed.flows.map(KnowledgeBaseAnswer.normalizeSlug).sorted())
                overlay.removed = removed.subsystems.isEmpty && removed.flows.isEmpty ? nil : removed
            case let .failed(reason):
                failure = "failed: \(reason)"
            }
        }
        overlay.lastRunAt = self.now()
        overlay.failed = failure
        if failure == nil {
            overlay.baseCommit = found.baseCommit
            overlay.files = found.changedHashes
            overlay.producer = producer
        }
        let finalOverlay = overlay
        _ = await offPool { saveOverlay(finalOverlay) }
        log.agentRunEnd(scope: "overlay", mode: KnowledgeBaseRunMode.patch.rawValue, outcome: failure ?? "saved",
                        result: result)
        log.update { totals in
            totals.written = written
            totals.removed = removedFiles
            totals.failed = failure == nil ? 0 : 1
        }
        let stopped: String? = self.generation(owner) != generation ? "cancelled" : nil
        log.end(durationMs: Int(Date().timeIntervalSince(started) * 1_000), stopped: stopped)
        trace("[canvas memory] kb.run.finish owner=\(board) repo=\(repoID) scope=overlay worktree=\(worktreeID) "
              + "harness=\(plan.harness.rawValue) minutes=\((stats.seconds / 6).rounded() / 10) turns=\(stats.turns) "
              + "toolCalls=\(stats.toolCalls) cost=\(stats.costUSD.map { String(format: "%.2f", $0) } ?? "?") "
              + "written=\(written) removedFiles=\(removedFiles) documents=\(overlay.documents ?? []) "
              + "hidden=\((overlay.removed?.subsystems ?? []) + (overlay.removed?.flows ?? [])) "
              + "outcome=\(failure ?? "saved") took=\(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        if let failure {
            onIssue?("Knowledge base: the worktree's update did not finish (\(failure.prefix(200))). It tries again "
                     + "the next time the board opens.")
        }
    }
}
