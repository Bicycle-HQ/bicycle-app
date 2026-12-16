import Base
import Foundation
import KnowledgeBase
import Runtime
import TelemetryKit

/// A run after a saved one is a patch unless the change is too wide (`KnowledgeBaseDecision`).
public typealias KnowledgeBaseRunning = @Sendable (KnowledgeBaseRunRequest) -> KnowledgeBaseRunResult

/// `Work` does not link `CodeGraphQuery`; the app passes it.
public typealias KnowledgeBaseNeighbours = @Sendable (_ database: URL, _ paths: [String], _ limit: Int) -> [String]

/// `Work` does not link `CodeGraphQuery`; the app passes it.
public typealias KnowledgeBaseBuildTargets = @Sendable (_ root: URL, _ paths: [String]) -> [String]

extension KnowledgeBaseScheduler {
    // MARK: - Lines

    public static func readingProjectLine(steps: Int) -> String {
        steps == 0 ? "Reading the project…" : "Reading the project · \(steps) step\(steps == 1 ? "" : "s")"
    }

    public static func updatingLine(files: Int, steps: Int) -> String {
        let head = "Updating the knowledge base for \(files) changed file\(files == 1 ? "" : "s")"
        return steps == 0 ? head + "…" : head + " · \(steps) step\(steps == 1 ? "" : "s")"
    }

    static func readingLine(mode: KnowledgeBaseRunMode, changedFiles: Int, steps: Int) -> String {
        mode == .patch ? updatingLine(files: changedFiles, steps: steps) : readingProjectLine(steps: steps)
    }

    public static let savingLine = "Saving the knowledge base…"
    public static let graphLine = "Building the code graph…"
    public static let queuedLine = "Knowledge base waits for another project's run to finish"

    /// When the agent is not installed or signed in, the run starts once it is.
    public static func waitsLine(agent: String) -> String { "Knowledge base waits for \(agent)" }

    /// Shown until the next run.
    public static func pausedLine(agent: String) -> String {
        "Knowledge base paused: the \(agent) plan's usage limit was reached. It continues the next time the board "
            + "opens."
    }

    /// Paused or waiting, not reading.
    public static func isIdleLine(_ line: String) -> Bool {
        line.hasPrefix("Knowledge base paused:") || line.hasPrefix("Knowledge base waits for ")
    }

    public static let defaultAgentRetryInterval: TimeInterval = 5 * 60

    // MARK: - State

    func kbStateURL(owner: UUID) -> URL {
        KnowledgeBaseState.url(ownerDirectory: archivist.ownerDirectory(ownerID: owner))
    }

    func loadKBState(owner: UUID) -> KnowledgeBaseState? {
        KnowledgeBaseState.load(ownerDirectory: archivist.ownerDirectory(ownerID: owner))
    }

    func saveKBState(_ state: KnowledgeBaseState, owner: UUID) {
        do {
            try state.save(ownerDirectory: archivist.ownerDirectory(ownerID: owner))
        } catch {
            trace("[canvas memory] kb state could not be saved owner=\(owner.uuidString): \(error.localizedDescription)")
        }
    }

    // MARK: - The plan

    /// `repo.json`'s producer when it names an agent CLI with a recipe, else the triggering board's plan.
    func knowledgeBaseModel(repoID: String, boardID: UUID) async -> KnowledgeBasePlan? {
        if let producer = RepoKnowledgeBase.readRecord(repoID: repoID, in: repos)?.producer,
           let stored = KnowledgeBasePlan.stored(producer) {
            return stored
        }
        if let knowledgeBasePlan { return await knowledgeBasePlan(boardID) }
        // Tests that pass no plan: the archivist plan, on its harness.
        return await plan(boardID).map { KnowledgeBasePlan(harness: $0.harness, model: $0.model, effort: $0.effort) }
    }

    /// Sets the producer when none is set or the one set is not an agent CLI.
    func recordOneRun(_ identity: RepoIdentity, folder: String, plan: KnowledgeBasePlan) {
        var record = RepoKnowledgeBase.readRecord(repoID: identity.repoID, in: repos)
            ?? RepoRecord(repoKey: identity.repoKey)
        record.originURL = record.originURL ?? identity.originURL
        record.defaultBranchRef = identity.defaultBranchRef ?? record.defaultBranchRef
        let key = RepoIdentity.folderKey(folder)
        if !record.foldersSeen.contains(key) { record.foldersSeen.append(key) }
        record.lastBaseRunAt = now()
        if record.producer.flatMap(KnowledgeBasePlan.stored) == nil { record.producer = plan.producer }
        do {
            try RepoKnowledgeBase.writeRecord(record, repoID: identity.repoID, in: repos)
        } catch {
            trace("[canvas memory] kb could not save repo.json for \(identity.repoID): \(error.localizedDescription)")
        }
    }

    func retryWhenAgentReady(owner: UUID, request: Request) {
        lock.lock()
        let first = agentWaits.insert(owner).inserted
        lock.unlock()
        guard first else { return }
        let generation = self.generation(owner)
        after(agentRetryInterval) { [self] in
            lock.lock()
            agentWaits.remove(owner)
            let subscribed = !(subscribers[owner]?.isEmpty ?? true)
            lock.unlock()
            guard subscribed, self.generation(owner) == generation else { return }
            trace("[canvas memory] kb run owner=\(owner.uuidString) re-checks its agent")
            start(owner: owner, request: request, trigger: "agent.ready")
        }
    }

    // MARK: - Patch inputs

    /// Returns the full-run reason instead when there are no documents or more than 60% are affected;
    /// an overlay (`allowWide`) patches anyway. Blocking.
    func makePatchInput(repoID: String, root: String, changes: KnowledgeBaseChanges, changeBytes: [String: Int],
                        from: String?, to: String?, citations: [String: [String]], known: Set<String>,
                        graphPath: String?, documentsOnly: Bool, allowWide: Bool = false,
                        writer explicitWriter: KnowledgeBaseWriter? = nil)
        -> (input: KnowledgeBasePatchInput?, reason: String?) {
        let writer = explicitWriter ?? KnowledgeBaseWriter(archivist: archivist, clock: now)
        guard let current = try? writer.current(repoID: repoID) else { return (nil, "documents.unreadable") }
        var neighbours: [String] = []
        if let graphPath, let neighbourQuery {
            neighbours = neighbourQuery(URL(fileURLWithPath: graphPath), changes.all,
                                        KnowledgeBaseDecision.neighbourLimit)
        }
        // Saved citations, else read from the document's text.
        var cited: [String: [String]] = [:]
        for (key, markdown) in current.documents {
            cited[key] = citations[key] ?? KnowledgeBaseWriter.citedPaths(in: markdown)
        }
        let resolver = KnowledgeBaseDecision.Resolver(known: known)
        let affected = KnowledgeBaseDecision.affectedDocuments(citations: cited,
                                                               touched: Set(changes.all + neighbours),
                                                               resolver: resolver)
        if let reason = KnowledgeBaseDecision.affectedReason(affected: affected.count,
                                                             documents: current.documents.count) {
            // An overlay has no full run: it patches whatever the share.
            if !allowWide || current.documents.isEmpty { return (nil, reason) }
            trace("[canvas memory] kb overlay patch is wide (\(reason)); an overlay patches anyway")
        }
        var overviewCited = cited
        overviewCited["overview"] = citations["overview"] ?? KnowledgeBaseWriter.citedPaths(in: current.overview)
        let uncited = KnowledgeBaseDecision.uncited(added: changes.added, citations: overviewCited, resolver: resolver)
        var stat = ""
        if let from, let to, from != to { stat = KnowledgeBaseDecision.diffStat(root: root, from: from, to: to) }
        if stat.isEmpty { stat = KnowledgeBaseDecision.listedStat(changes, bytes: changeBytes) }
        let input = KnowledgeBasePatchInput(
            diffStat: stat, added: changes.added, modified: changes.modified, deleted: changes.deleted,
            neighbours: neighbours, currentOverview: current.overview, documents: current.documents,
            affected: affected, uncited: uncited, documentsOnly: documentsOnly)
        return (input, nil)
    }

    // MARK: - One run

    /// Returns the line the board keeps once the run ends: the paused or waiting line, else nil.
    func oneRun(owner: UUID, request: Request, target: BaseTarget, trigger: String, log: RunLog) async -> String? {
        let started = Date()
        let board = owner.uuidString
        let generation = self.generation(owner)
        let repoID = target.identity.repoID
        let ownerDirectory = archivist.ownerDirectory(ownerID: owner)
        // Each step before the code graph logs how long it took, so a slow
        // setup names its step in the app log.
        @Sendable func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1_000) }

        // 1. The plan, and its agent.
        var step = Date()
        let foundPlan = await knowledgeBaseModel(repoID: repoID, boardID: summaryBoard(owner))
        Trace.line("kb step plan owner=\(board) found=\(foundPlan != nil) ms=\(ms(step))")
        guard let plan = foundPlan else {
            trace("[canvas memory] kb run owner=\(board) deferred: no knowledge base agent for the board")
            Trace.line("kb run owner=\(board) deferred reason=agent.unavailable: no knowledge base model for the board")
            log.run.write(.refreshDeferred(reason: "agent.unavailable"))
            return nil
        }
        step = Date()
        let usable = KnowledgeBasePlan.harnesses.contains(plan.harness) ? await agentAvailable(plan.harness) : false
        Trace.line("kb step agent_check owner=\(board) harness=\(plan.harness.rawValue) usable=\(usable) "
                   + "ms=\(ms(step))")
        guard usable else {
            let why = KnowledgeBasePlan.harnesses.contains(plan.harness)
                ? "\(plan.harness.rawValue) is not installed, not signed in, or its sign-in probe gave no answer; "
                    + "see the kb agent check line"
                : "\(plan.harness.rawValue) cannot run knowledge base jobs"
            Trace.line("kb run owner=\(board) deferred reason=agent.unavailable: \(why)")
            trace("[canvas memory] kb run owner=\(board) deferred: \(plan.harness.rawValue) is not installed or not "
                  + "signed in; waits for it")
            log.run.write(.refreshDeferred(reason: "agent.unavailable"))
            retryWhenAgentReady(owner: owner, request: request)
            return Self.waitsLine(agent: plan.agentName)
        }

        // 2. Scan.
        let root = URL(fileURLWithPath: target.root).standardizedFileURL
        struct Scan: Sendable {
            let code: [String]
            let documents: [String]
            let stamps: [String: FileStamp]
            let hashes: [String: String]
            let codeHashes: [String: String]
            let totalBytes: Int
            let folderDigest: String?
            let timings: String
        }
        let previous: KnowledgeBaseState? = await offPool { [self] in loadKBState(owner: owner) }
        Trace.line("kb step state_load owner=\(board) found=\(previous != nil) ms=\(ms(step))")
        step = Date()
        let scan: Scan = await offPool {
            var at = Date()
            let listed = KnowledgeBaseState.listedPaths(repoPath: target.root)
            let listMs = ms(at)
            at = Date()
            let stamps = KnowledgeBaseState.stamps(listed.code + listed.documents, root: root,
                                                   reusing: previous?.stamps ?? [:])
            let hashes = stamps.mapValues(\.hash)
            let codeSet = Set(listed.code)
            let codeHashes = hashes.filter { codeSet.contains($0.key) }
            let hashMs = ms(at)
            at = Date()
            let folderDigest = target.source == .folder ? KnowledgeBaseState.folderDigest(repoPath: target.root) : nil
            let digestMs = ms(at)
            return Scan(code: listed.code, documents: listed.documents, stamps: stamps, hashes: hashes,
                        codeHashes: codeHashes, totalBytes: stamps.values.reduce(0) { $0 + $1.size },
                        folderDigest: folderDigest,
                        timings: "list_ms=\(listMs) hash_ms=\(hashMs) digest_ms=\(digestMs)")
        }
        Trace.line("kb step scan owner=\(board) code=\(scan.code.count) documents=\(scan.documents.count) "
                   + "bytes=\(scan.totalBytes) \(scan.timings)")
        guard self.generation(owner) == generation else { return cancelled(board) }
        if scan.code.isEmpty, scan.documents.isEmpty {
            trace("[canvas memory] kb run owner=\(board) skipped: no source files and no documents")
            return nil
        }
        // Nothing changed since a complete run with the same prompt: no run.
        let changes = KnowledgeBaseChanges.between(old: previous?.files ?? [:], new: scan.hashes)
        let forced = trigger == "rebuild" || trigger == "rewrite"
        if !forced, let previous, previous.failed == nil, !previous.pending,
           previous.promptVersion == KnowledgeBasePrompt.version, changes.isEmpty {
            trace("[canvas memory] kb run owner=\(board) skipped: no listed file changed")
            if previous.head != target.baseCommit || previous.folderDigest != scan.folderDigest
                || previous.stamps != scan.stamps {
                var state = previous
                state.head = target.baseCommit
                state.folderDigest = scan.folderDigest
                state.stamps = scan.stamps
                _ = whileCurrent(owner, generation) { saveKBState(state, owner: owner) }
            }
            return nil
        }

        let documentsOnly = scan.code.isEmpty
        step = Date()
        let changeBytes: [String: Int] = await offPool {
            if let from = previous?.head, let to = target.baseCommit, from != to,
               let bytes = KnowledgeBaseDecision.changedBytes(root: target.root, from: from, to: to) {
                return bytes
            }
            var sizes: [String: Int] = [:]
            for path in changes.added + changes.modified { sizes[path] = scan.stamps[path]?.size }
            return sizes
        }
        Trace.line("kb step change_bytes owner=\(board) changed=\(changes.all.count) ms=\(ms(step))")
        let changedBytes = changes.all.reduce(0) { $0 + (changeBytes[$1] ?? 0) }
        var fullReason = KnowledgeBaseDecision.fullReason(
            previous: previous, trigger: trigger, promptVersion: KnowledgeBasePrompt.version, changes: changes,
            listedFiles: scan.hashes.count, changedBytes: changedBytes, totalBytes: scan.totalBytes,
            oldPaths: previous.map { Array($0.files.keys) } ?? [], newPaths: Array(scan.hashes.keys))
        if fullReason == nil, changes.isEmpty {
            // A failed or unfinished patch with nothing changed since the last save: nothing to patch.
            trace("[canvas memory] kb run owner=\(board) skipped: no listed file changed since the last save")
            return nil
        }
        let producer = KnowledgeBaseProducer(harness: plan.harness.rawValue, model: plan.model, effort: plan.effort,
                                             route: "cli", promptVersion: KnowledgeBasePrompt.version)
        step = Date()
        _ = await offPool { [self] in recordOneRun(target.identity, folder: request.repoPath, plan: plan) }
        Trace.line("kb step record owner=\(board) ms=\(ms(step))")

        // 3. One knowledge base run at a time across the app.
        step = Date()
        let gateBusy = runGate.isBusy
        if gateBusy { progress(owner, Self.queuedLine) }
        await runGate.acquire()
        defer { runGate.release() }
        Trace.line("kb step gate_wait owner=\(board) busy=\(gateBusy) ms=\(ms(step))")
        Trace.line("kb pre-graph owner=\(board) trigger=\(trigger) full=\(fullReason != nil) total_ms=\(ms(started))")
        guard self.generation(owner) == generation else { return cancelled(board) }

        // 4. The code graph and the build targets.
        var graphPath: String?
        var targets = [""]
        if !documentsOnly {
            progress(owner, Self.graphLine)
            guard await updateCodeGraph(boardID: owner, root: root, hashes: scan.codeHashes, generation: generation,
                                        log: log) else { return cancelled(board) }
            let database = graphURL(boardID: owner)
            if FileManager.default.fileExists(atPath: database.path) { graphPath = database.path }
            if let buildTargets {
                targets = await offPool { buildTargets(root, scan.code) }
            }
        }

        var patch: KnowledgeBasePatchInput?
        var affectedCount = 0
        if fullReason == nil {
            let graphPath = graphPath
            let made: (input: KnowledgeBasePatchInput?, reason: String?) = await offPool { [self] in
                makePatchInput(repoID: repoID, root: target.root, changes: changes, changeBytes: changeBytes,
                               from: previous?.head, to: target.baseCommit, citations: previous?.citations ?? [:],
                               known: Set(scan.hashes.keys).union(previous.map { Array($0.files.keys) } ?? []),
                               graphPath: graphPath, documentsOnly: documentsOnly)
            }
            fullReason = made.reason
            if fullReason == nil, let input = made.input {
                patch = input
                affectedCount = input.affectedDocuments.count
            }
        }
        let mode: KnowledgeBaseRunMode = patch != nil ? .patch : documentsOnly ? .documents : .full
        let scope = mode == .patch ? "patch" : "full"
        var listing: String?
        if mode == .documents {
            let made = await offPool { KnowledgeBaseDocumentListing.make(root: root, paths: scan.documents) }
            listing = made.text
        }

        log.start(trigger: trigger, scope: scope, mode: mode.rawValue, producer: producer)
        var state = previous ?? KnowledgeBaseState()
        state.pending = true
        state.startedAt = now()
        state.mode = mode.rawValue
        state.harness = plan.harness.rawValue
        state.model = plan.model
        state.effort = plan.effort
        guard whileCurrent(owner, generation, { saveKBState(state, owner: owner) }) else { return cancelled(board) }
        trace("[canvas memory] kb.run.start owner=\(board) repo=\(repoID) scope=\(scope) harness=\(plan.harness.rawValue) "
              + "model=\(plan.model ?? "default") effort=\(plan.effort ?? "default") mode=\(mode.rawValue) "
              + "trigger=\(trigger) code=\(scan.code.count) documents=\(scan.documents.count) "
              + "changed=\(changes.count) (added=\(changes.added.count) modified=\(changes.modified.count) "
              + "deleted=\(changes.deleted.count)) changedBytes=\(changedBytes) totalBytes=\(scan.totalBytes) "
              + (patch.map { "affected=\(affectedCount)/\($0.documents.count) neighbours=\($0.neighbours.count) "
                    + "uncited=\($0.uncited?.count ?? 0) " } ?? "")
              + "reason=\(fullReason ?? "patch") patchesSinceFull=\(previous?.patchesSinceFull ?? 0) \(target.traceText)")

        // 5. The agent run.
        let changedFiles = changes.count
        progress(owner, Self.readingLine(mode: mode, changedFiles: changedFiles, steps: 0))
        guard let token = token(boardID: owner, generation: generation) else { return cancelled(board) }
        defer { release(token, boardID: owner) }
        let steps = StepRelay()
        let runRequest = KnowledgeBaseRunRequest(
            harness: plan.harness, mode: mode, model: plan.model, effort: plan.effort, repo: root.path,
            graphDatabase: graphPath, targets: targets, documentListing: listing, patch: patch,
            boardID: summaryBoard(owner), cancellation: token,
            progress: { [self] update in
                switch update.phase {
                case .reading:
                    if steps.advance(to: update.steps) {
                        progress(owner, Self.readingLine(mode: mode, changedFiles: changedFiles, steps: update.steps))
                    }
                case .saving:
                    progress(owner, Self.savingLine)
                }
            },
            tracePath: ownerDirectory.appendingPathComponent("kb-last-run.jsonl"))
        let run = kbRunner
        let result: KnowledgeBaseRunResult = await offPool { run(runRequest) }
        let stats = result.stats
        let minutes = (stats.seconds / 6).rounded() / 10

        // 6. Save: after the first L1, under the generation.
        var outcomeLine = result.outcome.line
        var written = 0
        var removedCount = 0
        var saved = false
        if var answer = result.answer {
            if mode == .patch, let patch {
                let trimmed = answer.overview.droppingNumberOnlyChanges(current: patch.currentOverview)
                answer.overview = trimmed.overview
                if !trimmed.dropped.isEmpty {
                    trace("[canvas memory] kb run owner=\(board) patch kept overview sections whose only change "
                          + "was line numbers: \(trimmed.dropped.joined(separator: ", "))")
                }
            }
            progress(owner, Self.savingLine)
            let waitStarted = Date()
            while l1Pending(summaryBoard(owner)), Date().timeIntervalSince(waitStarted) < l1WaitLimit {
                try? await Task.sleep(for: .seconds(1))
                guard self.generation(owner) == generation else { return cancelled(board) }
            }
            let writer = KnowledgeBaseWriter(archivist: archivist, clock: now)
            let answer = answer
            let saving: SaveOutcome = await offPool { [self] in
                var outcome = SaveOutcome.cancelled
                whileCurrent(owner, generation) {
                    do {
                        outcome = .saved(try writer.write(answer, mode: mode, repoID: repoID))
                    } catch {
                        outcome = .failed(error.localizedDescription)
                    }
                }
                return outcome
            }
            switch saving {
            case .cancelled:
                return cancelled(board)
            case let .saved(value):
                saved = true
                written = value.written.count
                removedCount = value.removed.count
                state.citations = value.citations
                if !value.fileErrors.isEmpty {
                    trace("[canvas memory] kb run owner=\(board) file errors: \(value.fileErrors.joined(separator: "; "))")
                }
            case let .failed(reason):
                outcomeLine = "failed: \(reason)"
            }
        }

        // 7. The state.
        state.pending = false
        state.stamps = scan.stamps
        state.finishedAt = now()
        state.outcome = outcomeLine
        state.minutes = minutes
        state.turns = stats.turns
        state.toolCalls = stats.toolCalls
        state.costUSD = stats.costUSD
        if saved {
            state.failed = nil
            state.head = target.baseCommit
            state.files = scan.hashes
            state.totalBytes = scan.totalBytes
            state.folderDigest = scan.folderDigest
            state.promptVersion = KnowledgeBasePrompt.version
            if mode == .patch {
                state.patchesSinceFull += 1
            } else {
                state.lastFullAt = state.finishedAt
                state.patchesSinceFull = 0
            }
        } else {
            state.failed = switch result.outcome {
            case .planLimit: "planLimit"
            case .waitsForAgent: "waitsForAgent"
            case .cancelled: "cancelled"
            case .timedOut: "timedOut"
            case .invalid: "invalid"
            default: outcomeLine
            }
        }
        let finalState = state
        let stateSaved = await offPool { [self] in
            whileCurrent(owner, generation) { saveKBState(finalState, owner: owner) }
        }
        let outcomeName: String = saved ? "saved" : (state.failed ?? "failed")
        trace("[canvas memory] kb.run.finish owner=\(board) repo=\(repoID) scope=\(scope) harness=\(plan.harness.rawValue) "
              + "model=\(plan.model ?? "default") mode=\(mode.rawValue) minutes=\(minutes) turns=\(stats.turns) "
              + "toolCalls=\(stats.toolCalls) cost=\(stats.costUSD.map { String(format: "%.2f", $0) } ?? "?") "
              + "repaired=\(stats.repaired) written=\(written) removed=\(removedCount) changed=\(changes.count) "
              + "affected=\(affectedCount) reason=\(fullReason ?? "patch") patchesSinceFull=\(state.patchesSinceFull) "
              + "outcome=\(outcomeName) detail=\(outcomeLine) "
              + "took=\(String(format: "%.1f", Date().timeIntervalSince(started)))s")
        log.agentRunEnd(scope: scope, mode: mode.rawValue, outcome: outcomeName, result: result)
        log.update { totals in
            totals.written = written
            totals.removed = removedCount
            totals.failed = saved ? 0 : 1
        }
        guard stateSaved else { return cancelled(board) }

        // The first saved full run removes the module notes and the boards' own overviews, once.
        if saved, mode != .patch {
            let boards = lock.withLock { Array(subscribers[owner] ?? []) }
            let archivist = self.archivist
            _ = await offPool { KnowledgeBaseCleanup.afterFullRun(repoID: repoID, boards: boards, archivist: archivist) }
        }

        // 8. What the board shows.
        switch result.outcome {
        case .answer:
            if !saved {
                onIssue?("Knowledge base: the \(plan.agentName) answer could not be saved (\(outcomeLine)). It tries "
                         + "again the next time the board opens.")
            }
            return nil
        case let .planLimit(detail):
            onIssue?("Knowledge base paused: the \(plan.agentName) plan's usage limit was reached (\(detail)). It "
                     + "continues the next time the board opens.")
            log.update { $0.stopped = "planLimit" }
            return Self.pausedLine(agent: plan.agentName)
        case .waitsForAgent:
            retryWhenAgentReady(owner: owner, request: request)
            return Self.waitsLine(agent: plan.agentName)
        case .cancelled:
            return nil
        case .invalid, .failed, .timedOut:
            onIssue?("Knowledge base: the \(plan.agentName) run did not finish (\(result.outcome.line.prefix(200))). "
                     + "It tries again the next time the board opens.")
            return nil
        }
    }
}

enum SaveOutcome: Sendable {
    case cancelled
    case saved(KnowledgeBaseWriter.Result)
    case failed(String)
}

/// The highest step count seen, so the line moves only forward.
final class StepRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var steps = -1

    func advance(to value: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard value > steps else { return false }
        steps = value
        return true
    }
}
