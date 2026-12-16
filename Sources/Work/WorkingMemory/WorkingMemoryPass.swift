import Base
import Runtime
import KnowledgeBase
import Foundation

/// A value, not a settings read, so `CanvasCore` does not depend on where settings live.
public struct WorkingMemoryConfig: Sendable, Equatable {
    /// Anthropic only; chat completions use the endpoint's own effort.
    public var effort: String

    /// The global RAG (L2) switch, off by default; off, jobs update L1 only.
    public var retrievalEnabled: Bool

    /// Empty is the model's default.
    public var knowledgeBaseEffort: String

    public init(effort: String = "medium", retrievalEnabled: Bool = false,
                knowledgeBaseEffort: String = VoiceTuningSettings.defaultKnowledgeBaseEffort) {
        self.effort = effort
        self.retrievalEnabled = retrievalEnabled
        self.knowledgeBaseEffort = knowledgeBaseEffort
    }
}

/// Keeps a board's working memory: after each job (and each Jev-approved voice turn) one model call rewrites it; jobs with no board go to `fallback`.
/// One run per board at a time; work arriving meanwhile is held for one follow-up run. Runs never sit on `factQueue`.
/// On the ChatGPT route the client enforces the token cap, and an answer with no reported usage fails. A stale save version re-reads and runs once more.
public final class WorkingMemoryPass: FactStoreDraining, @unchecked Sendable {

    private let fallback: any FactStoreWriting
    private let store: any WorkingMemoryStore
    private let config: @Sendable () -> WorkingMemoryConfig
    private let route: @Sendable (UUID) async -> MemoryRoute?
    private let resolveFallback: @Sendable (UUID) async -> ModelFallbackRoute?
    private let ledger: (any ConversationLedger)?
    private let scope: @Sendable (UUID, String) -> ConversationScope
    private let boardItems: @Sendable (UUID) -> String
    private let project: @Sendable (String) -> String
    private let transcriptPath: @Sendable (String, String) -> String?
    private let transport: any ModelCalling
    private let clock: @Sendable () -> Date
    private let trace: @Sendable (String) -> Void
    private let onIssue: (@Sendable (String) -> Void)?
    private let jevEndpoint: @Sendable () -> JevEndpoint?
    private let jevTransport: L1UpdateCheck.Transport

    public static let conversationTurns = 40

    public init(
        fallback: any FactStoreWriting,
        store: any WorkingMemoryStore,
        config: @escaping @Sendable () -> WorkingMemoryConfig,
        route: @escaping @Sendable (UUID) async -> MemoryRoute?,
        resolveFallback: @escaping @Sendable (UUID) async -> ModelFallbackRoute? = { _ in nil },
        ledger: (any ConversationLedger)? = nil,
        scope: @escaping @Sendable (UUID, String) -> ConversationScope = { .board(id: $0, sessionID: $1) },
        boardItems: @escaping @Sendable (UUID) -> String = { _ in "" },
        project: @escaping @Sendable (String) -> String = WorkingMemoryPass.readProject,
        transcriptPath: @escaping @Sendable (String, String) -> String? = {
            DispatchActivityMonitor.transcriptPath(sessionID: $0, cwd: $1)
        },
        transport: any ModelCalling = HTTPModelClient(traceComponent: "working-memory.http"),
        clock: @escaping @Sendable () -> Date = Date.init,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
        onIssue: (@Sendable (String) -> Void)? = nil,
        jevEndpoint: @escaping @Sendable () -> JevEndpoint? = { nil },
        jevTransport: @escaping L1UpdateCheck.Transport = L1UpdateCheck.urlSession
    ) {
        self.fallback = fallback
        self.store = store
        self.config = config
        self.route = route
        self.resolveFallback = resolveFallback
        self.ledger = ledger
        self.scope = scope
        self.boardItems = boardItems
        self.project = project
        self.transcriptPath = transcriptPath
        self.transport = transport
        self.clock = clock
        self.trace = trace
        self.onIssue = onIssue
        self.jevEndpoint = jevEndpoint
        self.jevTransport = jevTransport
    }

    /// Empty for a board whose canvas has not been opened this launch.
    public static func boardItems(from registry: any BoardContextMirrorReading) -> @Sendable (UUID) -> String {
        { registry.summary(for: $0) ?? "" }
    }

    /// Runs one `git ls-files`. Empty when the path is empty or unreadable.
    public static let readProject: @Sendable (String) -> String = { repoPath in
        guard !repoPath.isEmpty, let context = try? RepoContextReader.read(repoPath: repoPath) else { return "" }
        return MemoryManagerInputs.projectText(context)
    }

    // MARK: - FactStoreWriting

    public func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                                 at: Date) -> FactStorePass.PassResult {
        fallback.recordDispatched(sessionID: sessionID, repoPath: repoPath, turnID: turnID, digest: digest, at: at)
    }

    public func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                            at: Date) -> FactStorePass.PassResult {
        fallback.recordTyped(sessionID: sessionID, repoPath: repoPath, turnID: turnID, message: message, at: at)
    }

    public func recordJobFinished(_ job: BackgroundJobResult,
                                  completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        guard let boardID = job.boardID else {
            fallback.recordJobFinished(job, completion: completion)
            return
        }

        enqueue(Pending(job: job, sessionID: job.sessionID, completion: completion), boardID: boardID)
    }

    /// A voice turn is held at most once: one follow-up covers every turn behind a run.
    private func enqueue(_ pending: Pending, boardID: UUID) {
        lock.lock()
        if running.contains(boardID) {
            let heldTurn = held[boardID]?.contains { $0.job == nil } ?? false
            if pending.job != nil || !heldTurn {
                held[boardID, default: []].append(pending)
            }
            lock.unlock()
            return
        }
        running.insert(boardID)
        inFlight.enter()
        lock.unlock()

        Task.detached(priority: .utility) { [self] in
            await runLoop(boardID: boardID, first: [pending])
        }
    }

    // MARK: - The per-turn check

    /// Returns at once; the check and any rewrite run in the background.
    public func turnRecorded(boardID: UUID, sessionID: String) {
        inFlight.enter()
        Task.detached(priority: .utility) { [self] in
            defer { inFlight.leave() }
            let line = "working memory check board=\(boardID.uuidString)"
            let turns = ledger.flatMap { try? $0.recentTurns(scope(boardID, sessionID), count: Self.checkTurns) } ?? []
            let latest = L1UpdateCheck.latestTurn(turns)
            guard !latest.isEmpty else {
                trace("\(line) skipped: no turn recorded")
                return
            }
            let currentL1 = ((try? store.load(boardID: boardID)) ?? nil)?.renderCappedForVoice().text ?? ""
            // Without a Jev answer, the memory model is asked, same threshold.
            var answered: (p: Double, source: String)?
            if let endpoint = jevEndpoint() {
                do {
                    let request = try L1UpdateCheck.request(endpoint: endpoint, latestTurn: latest, currentL1: currentL1)
                    if let p = L1UpdateCheck.probability(from: try await jevTransport(request)) {
                        answered = (p, "jev")
                    } else {
                        trace("\(line) jev failed: the answer had no \(L1UpdateCheck.questionKey); asking the memory model")
                    }
                } catch {
                    trace("\(line) jev failed: \(error.localizedDescription); asking the memory model")
                }
            } else {
                trace("\(line) jev not configured; asking the memory model")
            }
            if answered == nil {
                switch await modelProbability(boardID: boardID, latest: latest, currentL1: currentL1) {
                case let .success(p): answered = (p, "memory-model")
                case let .failure(reason):
                    trace("\(line) failed: \(reason.message)")
                    return
                }
            }
            guard let answered else { return }
            let update = answered.p >= L1UpdateCheck.threshold
            trace("\(line) p=\(String(format: "%.2f", answered.p)) update=\(update ? "yes" : "no") source=\(answered.source)")
            guard update else { return }
            enqueue(Pending(job: nil, sessionID: sessionID, completion: nil), boardID: boardID)
        }
    }

    struct CheckFailure: Error { let message: String }

    /// Asked at low effort on every route; the rewrite keeps the configured effort.
    private func modelProbability(boardID: UUID, latest: [ConversationMessage],
                                  currentL1: String) async -> Result<Double, CheckFailure> {
        guard let resolved = await route(boardID) else {
            return .failure(CheckFailure(message: "no credential for the memory model's route"))
        }
        guard let model = Self.model(for: resolved.credential, configured: resolved.model) else {
            return .failure(CheckFailure(message: "the endpoint has no model configured"))
        }
        let request: URLRequest
        do {
            request = try VoiceRequest.buildMemoryManager(
                credential: resolved.credential.asking(effort: L1UpdateCheck.endpointEffort),
                system: L1UpdateCheck.modelSystem,
                user: L1UpdateCheck.modelUser(latestTurn: latest, currentL1: currentL1),
                model: model, effort: L1UpdateCheck.modelEffort)
        } catch {
            return .failure(CheckFailure(message: "could not build the request: \(error)"))
        }
        switch await transport.call(ModelCall(request: HTTPRequest(request), wireFormat: resolved.credential.wireFormat,
                                              authorize: resolved.authorize,
                                              characterCap: WorkingMemory.maxRenderedCharacters)) {
        case let .success(reply):
            guard let p = L1UpdateCheck.probability(fromText: reply.text) else {
                return .failure(CheckFailure(message: "the memory model's answer had no probability"))
            }
            return .success(p)
        case let .failure(failure):
            return .failure(CheckFailure(message: "the memory model's call failed: \(failure)"))
        }
    }

    static let checkTurns = 12

    /// A failed run already reaches `onIssue`; callers need not log it again.
    public func runsManager(for job: BackgroundJobResult) -> Bool {
        job.boardID != nil
    }

    // MARK: - FactStoreDraining

    public func drain(timeout: TimeInterval) -> Bool {
        inFlight.wait(timeout: .now() + max(0, timeout)) == .success
    }

    /// The wait blocks a dispatch thread, not the cooperative pool.
    public func drainOffPool(timeout: TimeInterval) async -> Bool {
        await OffPool.run(qos: .userInitiated) { [self] in drain(timeout: timeout) }
    }

    // MARK: - Coalescing

    /// A job, or a voice turn Jev said changes L1 (`job == nil`).
    private struct Pending: Sendable {
        let job: BackgroundJobResult?
        let sessionID: String
        let completion: (@Sendable (JobRecordOutcome) -> Void)?
    }

    private let lock = NSLock()
    private var running: Set<UUID> = []
    private var held: [UUID: [Pending]] = [:]
    /// Entered and left once per board loop, so `drain` waits for every loop.
    private let inFlight = DispatchGroup()

    private func runLoop(boardID: UUID, first: [Pending]) async {
        var batch = first
        while true {
            batch = skipRecorded(boardID: boardID, batch)
            if !batch.isEmpty {
                let outcome = await run(boardID: boardID, jobs: batch.compactMap(\.job),
                                        sessionID: batch.last!.sessionID)
                for pending in batch { pending.completion?(outcome) }
            }
            guard let next = takeHeld(boardID: boardID) else { return }
            batch = next
        }
    }

    /// A job is folded in once, even if replayed after a quit. An unreadable memory skips nothing.
    private func skipRecorded(boardID: UUID, _ batch: [Pending]) -> [Pending] {
        guard let recorded = try? store.load(boardID: boardID)?.recordedJobIDs, !recorded.isEmpty else {
            return batch
        }
        let known = Set(recorded)
        var fresh: [Pending] = []
        for pending in batch {
            if let job = pending.job, known.contains(job.jobID) {
                trace("working memory board=\(boardID.uuidString) job=\(job.jobID) skipped: already in memory")
                pending.completion?(.skipped("already in memory"))
            } else {
                fresh.append(pending)
            }
        }
        return fresh
    }

    /// Clear Board: drops held jobs and turns; a running pass finishes. Returns how many were dropped.
    @discardableResult
    public func dropHeld(boardID: UUID) -> Int {
        let dropped: [Pending] = {
            lock.lock(); defer { lock.unlock() }
            return held.removeValue(forKey: boardID) ?? []
        }()
        for pending in dropped { pending.completion?(.skipped("board cleared")) }
        return dropped.count
    }

    /// One lock hold, so a job cannot slip in between "nothing held" and "not running".
    private func takeHeld(boardID: UUID) -> [Pending]? {
        lock.lock(); defer { lock.unlock() }
        if let next = held.removeValue(forKey: boardID), !next.isEmpty { return next }
        running.remove(boardID)
        inFlight.leave()
        return nil
    }

    // MARK: - One run

    private struct Report {
        var outcome: JobRecordOutcome
        var version: Int
        var diskChars: Int
        var cacheEntries: Int
        var reply: ModelReply?
    }

    private func run(boardID: UUID, jobs: [BackgroundJobResult], sessionID: String) async -> JobRecordOutcome {
        let report = await attemptRun(boardID: boardID, jobs: jobs, sessionID: sessionID)
        var line = "working memory board=\(boardID.uuidString) outcome=\(Self.name(report.outcome)) "
            + "v=\(report.version) disk=\(report.diskChars)chars cache=\(report.cacheEntries)entries"
        if let input = report.reply?.inputTokens { line += " in=\(input)tok" }
        if let output = report.reply?.outputTokens { line += " out=\(output)tok" }
        line += " stop=\(report.reply?.stopReason ?? "none")"
        if case let .failed(detail) = report.outcome {
            line += " detail=\(detail.replacingOccurrences(of: "\n", with: " ").prefix(300))"
        }
        trace(line)

        switch report.outcome {
        case .saved, .skipped:
            break
        case .truncated:
            onIssue?("Working memory not updated: the answer was cut off at the \(WorkingMemory.maxTokens)-token limit twice")
        case .refused:
            onIssue?("Working memory not updated: the provider refused the update")
        case let .failed(detail):
            onIssue?("Working memory not updated: \(detail)")
        }
        return report.outcome
    }

    private func attemptRun(boardID: UUID, jobs: [BackgroundJobResult], sessionID: String) async -> Report {
        let settings = config()
        let latestSessionID = jobs.last?.sessionID ?? sessionID
        var report = Report(outcome: .failed("not run"), version: 0, diskChars: 0, cacheEntries: 0, reply: nil)

        guard let resolved = await route(boardID) else {
            report.outcome = .failed("no credential for the memory model's route")
            return report
        }
        let primary = resolved.credential
        guard let model = Self.model(for: primary, configured: resolved.model) else {
            trace("working memory board=\(boardID.uuidString) skipped: the endpoint has no model configured")
            report.outcome = .skipped("the endpoint has no model configured")
            return report
        }

        let jobRepoPath = jobs.reversed().lazy.compactMap { $0.repoPath }.first { !$0.isEmpty }

        var reranForStale = false
        while true {
            let memory: WorkingMemory?
            do {
                memory = try store.load(boardID: boardID, carryOverFromSessionID: latestSessionID)
            } catch {
                report.outcome = .failed(error.localizedDescription)
                return report
            }
            let expectedVersion = memory?.version ?? 0
            report.version = expectedVersion
            report.diskChars = memory?.disk.count ?? 0
            report.cacheEntries = memory?.cache.count ?? 0

            let repoPath = jobRepoPath ?? memory?.repoPath ?? ""
            let history = agentHistory(jobs: jobs, memory: memory, repoPath: repoPath)
            // The default reader runs `git ls-files`: off the cooperative pool.
            let project = self.project
            let projectText = await OffPool.run { project(repoPath) }
            let inputs = MemoryManagerInputs(
                currentMemory: memory?.render() ?? "",
                jobs: jobs,
                conversation: conversation(boardID: boardID, sessionID: latestSessionID),
                agentHistory: history.text,
                board: boardItems(boardID),
                project: projectText
            )
            let user = jobs.isEmpty ? inputs.render() + "\n\n" + MemoryManagerPrompt.turnNote : inputs.render()

            let reply: ModelReply
            switch await call(boardID: boardID, user: user, primary: primary, authorize: resolved.authorize,
                              model: model, effort: settings.effort) {
            case let .answered(answer):
                reply = answer
                report.reply = answer
            case let .ended(outcome, last):
                report.outcome = outcome
                report.reply = last
                return report
            }

            let output: MemoryManagerOutput
            switch MemoryManagerOutput.parse(reply.text) {
            case let .success(parsed):
                output = parsed
            case let .failure(error):
                report.outcome = .failed("could not read the memory manager's answer: \(error.localizedDescription)")
                return report
            }

            let now = clock()
            var offsets = memory?.transcriptOffsets ?? [:]
            for (session, offset) in history.offsets { offsets[session] = offset }
            let previous = Dictionary((memory?.cache ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            // Only the named entries are upserted or removed; no `<disk>` leaves the disk as it is.
            let upserts = output.entries.map { entry -> WorkingMemory.CacheEntry in
                let kept = previous[entry.id].map { $0.text == entry.text && $0.source == entry.source } ?? false
                return WorkingMemory.CacheEntry(id: entry.id, text: entry.text, source: entry.source,
                                                writtenAt: kept ? previous[entry.id]!.writtenAt : now)
            }
            let jobIDs = jobs.map(\.jobID)
            let carriedRepoPath = memory?.repoPath ?? (repoPath.isEmpty ? nil : repoPath)

            do {
                let saved = try store.update(boardID: boardID, expectedVersion: expectedVersion) { next in
                    next.repoPath = carriedRepoPath
                    if let disk = output.disk { next.disk = disk }
                    next.applyCache(upserts: upserts, removals: output.removals)
                    next.rebuildTranscriptionKeywords()
                    next.updatedAt = now
                    // A cache-only run keeps the disk's author, so the first-L1 check and empty-folder marker still see it.
                    if output.disk != nil {
                        next.producedByJob = jobIDs.isEmpty ? "voice turn" : jobIDs.joined(separator: ",")
                    }
                    next.transcriptOffsets = offsets
                    next.recordJobIDs(jobIDs)
                }
                report.outcome = .saved
                report.version = saved.version
                report.diskChars = saved.disk.count
                report.cacheEntries = saved.cache.count
                return report
            } catch WorkingMemoryStoreError.staleVersion(_, let expected, let found) where !reranForStale {
                trace("working memory board=\(boardID.uuidString) stale version (read \(expected), found \(found)); running again")
                reranForStale = true
                continue
            } catch {
                report.outcome = .failed(error.localizedDescription)
                return report
            }
        }
    }

    private enum CallResult {
        case answered(ModelReply)
        /// The reply is the last one received, for the trace.
        case ended(JobRecordOutcome, ModelReply?)
    }

    /// Recoveries: one retry after a stop at the limit, one call on the board agent's direct route after a refusal.
    private func call(boardID: UUID, user: String, primary: VoiceCredential,
                      authorize primaryAuthorize: ModelCall.Authorize?, model: String,
                      effort: String) async -> CallResult {
        var credential = primary
        var model = model
        var authorize = primaryAuthorize
        var triedFallback = false
        var retriedTruncation = false
        var lastReply: ModelReply?

        while true {
            let message = retriedTruncation ? user + "\n\n" + MemoryManagerPrompt.shorterMemoryNote : user
            let request: URLRequest
            do {
                request = try VoiceRequest.buildMemoryManager(credential: credential, system: MemoryManagerPrompt.system,
                                                              user: message, model: model, effort: effort)
            } catch {
                return .ended(.failed("could not build the request: \(error)"), lastReply)
            }

            switch await transport.call(ModelCall(request: HTTPRequest(request), wireFormat: credential.wireFormat,
                                                  authorize: authorize,
                                                  characterCap: WorkingMemory.maxRenderedCharacters)) {
            case let .success(reply):
                lastReply = reply
                var truncated = MemoryManagerCall.isTruncated(stopReason: reply.stopReason)
                if !truncated, credential.wireFormat == .chatGPTResponses {
                    // The backend takes no output limit, so the client checks the reported output count.
                    guard let output = reply.outputTokens else {
                        return .ended(.failed("no usage reported; cap unverifiable"), reply)
                    }
                    truncated = output > WorkingMemory.maxTokens
                        || reply.text.count > WorkingMemory.maxRenderedCharacters
                }
                guard truncated else { return .answered(reply) }
                if retriedTruncation { return .ended(.truncated, reply) }
                trace("working memory board=\(boardID.uuidString) stop=\(reply.stopReason ?? "none"); retrying shorter")
                retriedTruncation = true

            case let .failure(.refused(provider, _)):
                trace("working memory board=\(boardID.uuidString) refused provider=\(provider)")
                guard !triedFallback, let fallback = await resolveFallback(boardID) else {
                    return .ended(.refused, lastReply)
                }
                trace("working memory board=\(boardID.uuidString) fallthrough route=\(fallback.route)")
                triedFallback = true
                credential = fallback.credential
                authorize = fallback.authorize
                switch fallback.credential.wireFormat {
                case .anthropicMessages: model = ModelCatalog.Role.memoryManagerClaude
                case .chatGPTResponses: model = ModelCatalog.Role.memoryManagerCodex
                case .openAIResponses, .openAIChatCompletions: model = fallback.model
                }
                retriedTruncation = false

            case let .failure(.http(status, body)):
                return .ended(.failed("http \(status): \(body.prefix(200))"), lastReply)
            case let .failure(.transport(detail)):
                return .ended(.failed(detail), lastReply)
            case .failure(.cancelled):
                return .ended(.failed("cancelled"), lastReply)
            }
        }
    }

    // MARK: - Inputs

    private func conversation(boardID: UUID, sessionID: String) -> String {
        guard let ledger else { return "" }
        let scope = scope(boardID, sessionID)
        let summary = (try? ledger.latestSummary(scope))?.text
        let turns = (try? ledger.recentTurns(scope, count: Self.conversationTurns)) ?? []
        return MemoryManagerInputs.conversationText(summary: summary, turns: turns)
    }

    /// A lookup reads its transcript from the last saved offset; a fork's own run id wins. A typed turn reads no transcript.
    private func agentHistory(jobs: [BackgroundJobResult], memory: WorkingMemory?,
                              repoPath: String) -> (text: String, offsets: [String: Int]) {
        var parts: [String] = []
        var offsets: [String: Int] = [:]

        for job in jobs {
            switch job.content {
            case let .dispatch(_, window):
                guard let window, let text = try? TrajectoryReader.read(window: window), !text.isEmpty else { continue }
                parts.append(text)

            case let .lookup(answer):
                let session = answer.sessionID.flatMap { $0.isEmpty ? nil : $0 } ?? job.sessionID
                let cwd = job.repoPath ?? repoPath
                guard let path = transcriptPath(session, cwd) else { continue }
                let start = offsets[session] ?? memory?.transcriptOffsets[session] ?? 0
                let tail = TranscriptTail(path: path, startOffset: UInt64(max(0, start)))
                var lines: [String] = []
                for _ in 0..<4 {
                    let polled = tail.poll()
                    if polled.isEmpty { break }
                    lines += polled
                }
                offsets[session] = Int(Self.lineEnd(path: path, before: tail.offset, notBefore: UInt64(max(0, start))))
                guard !lines.isEmpty else { continue }
                var text = TrajectoryReader.flatten(jsonl: lines.joined(separator: "\n"), rootUUID: "",
                                                    headTruncated: true)
                // `flatten`'s head-truncation note does not describe a tail read.
                if text.hasPrefix("["), let newline = text.firstIndex(of: "\n") {
                    text = String(text[text.index(after: newline)...])
                }
                if !text.isEmpty { parts.append(text) }

            case .typed:
                continue
            }
        }
        return (parts.joined(separator: "\n"), offsets)
    }

    /// `TranscriptTail` counts an unterminated last line in `offset`; saving that would skip the rest of the line forever.
    static func lineEnd(path: String, before offset: UInt64, notBefore floor: UInt64) -> UInt64 {
        guard offset > floor, let handle = FileHandle(forReadingAtPath: path) else { return min(offset, floor) }
        defer { try? handle.close() }
        let span = min(offset - floor, UInt64(TranscriptTail.maxBytesPerPoll))
        let start = offset - span
        guard (try? handle.seek(toOffset: start)) != nil,
              let data = try? handle.read(upToCount: Int(span)), UInt64(data.count) == span
        else { return floor }
        guard let last = data.lastIndex(of: UInt8(ascii: "\n")) else { return start == floor ? floor : start }
        return start + UInt64(data.distance(from: data.startIndex, to: last)) + 1
    }

    // MARK: - Routes

    private static func model(for credential: VoiceCredential, configured: String?) -> String? {
        if let configured, !configured.isEmpty { return configured }
        switch credential.wireFormat {
        case .anthropicMessages: return ModelCatalog.Role.memoryManagerClaude
        case .chatGPTResponses: return ModelCatalog.Role.memoryManagerCodex
        case .openAIResponses, .openAIChatCompletions: return nil
        }
    }

    private static func name(_ outcome: JobRecordOutcome) -> String {
        switch outcome {
        case .saved: "saved"
        case .truncated: "truncated"
        case .refused: "refused"
        case .failed: "failed"
        case .skipped: "skipped"
        }
    }
}
