import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Supervises agent runs: journaled before spawn, every end state a sentence, cancel kills. No limit on concurrent runs.
/// Work runs on a dedicated `DispatchQueue`, never `Task.detached`: a run has no maximum duration.
/// It never speaks; it reports `RunEvent`s and `VoiceModel` decides what to say.
@MainActor
@Observable
public final class LookupCoordinator: RunEvents {

    /// The fourth parameter answers permission asks (`nil` denies); the fifth and sixth are called on the runner's thread.
    public typealias Runner = @Sendable (
        LookupRequest, HarnessRunSettings, ProcessRunner.CancelToken,
        AgentConversation.PermissionHandler?, @escaping @Sendable (String) -> Void,
        @escaping @Sendable (AgentStreamEvent) -> Void
    ) -> Result<LookupAnswer, LookupFailure>

    public static let maxActivityLines = 200

    /// `nonisolated` so a test's `@Sendable` runner can size a fixture against it.
    public nonisolated static let maxEvents = 400

    /// Oldest first. Terminal runs stay for the life of the launch.
    public private(set) var runs: [WorkRun] = [] {
        didSet { LiveRuns.publish(Set(runs.lazy.filter { !$0.state.isTerminal }.map(\.id))) }
    }
    /// Oldest first. A run belongs to exactly one task; a task can have several runs.
    public private(set) var tasks: [WorkTask] = []

    /// False when the message could not be sent.
    public var messenger: @Sendable (_ sessionID: String, _ text: String) -> Bool = { sessionID, text in
        AgentStdinRegistry.shared.deliver(text, toSessionID: sessionID)
    }

    /// Read and cleared synchronously by `start`, so it cannot leak into another run.
    private var carriedSettings: HarnessRunSettings?

    /// Installed by `SessionManager`. `nil` means the run refuses what it is asked.
    public var permissionHandler: (@MainActor (WorkRun) -> AgentConversation.PermissionHandler?)?

    /// Questions the runs asked the person and nobody has answered yet, oldest first. Part of each run's state.
    public internal(set) var questions: [AgentQuestion] = []
    /// A question opened (`restored` false: show and say it), or came back when its board opened (show it).
    public var onQuestionAsked: ((AgentQuestion, WorkRun, _ restored: Bool) -> Void)?
    /// A question changed (an item answered) or closed; the app updates its surfaces.
    public var onQuestionChanged: ((AgentQuestion, _ open: Bool) -> Void)?
    /// The live runs waiting on a question, by question id.
    var questionWaiters: [String: CheckedContinuation<PermissionDecision, Never>] = [:]
    /// Boards whose journaled questions are already loaded this launch.
    var questionBoardsLoaded: Set<UUID> = []

    /// For cleanup, not speech: `SessionManager` denies anything the run was still blocked on.
    public var onClosed: ((WorkRun) -> Void)?

    /// Fires when a queued run reaches its runner, which can be later than `.started`.
    public var onRunning: ((WorkRun) -> Void)?
    public var onLedgerError: ((String) -> Void)?

    public var onTaskResumed: ((UUID) -> Void)?
    public var trace: (@Sendable (String) -> Void)?

    /// `nil` writes nothing.
    public var workingMemory: (any WorkingMemoryCacheWriting)?
    private var inFlightWrittenAt: [UUID: Date] = [:]
    private var inFlightStepPending: Set<UUID> = []
    /// Skips rewriting an unchanged entry into the prompt.
    private var inFlightWrittenText: [UUID: String] = [:]
    /// Provisional: a run can report many steps a second, and each write is a file write.
    static let inFlightStepWriteGap: TimeInterval = 2
    /// Submitting returns at once; chunking and embedding run on the index's own worker.
    public var boardRetrieval: BoardRetrievalIndex?
    public var browserToolsForBoard: (@MainActor (UUID) -> BrowserToolsEndpoint?)?
    /// The board's folder; a change run inside it is held behind the board's other change run. `nil` in tests.
    public var boardFolder: (@MainActor (UUID) -> String?)?
    /// One change run at a time per board.
    private var changeRunOnBoard: [UUID: UUID] = [:]
    public var boardChangeRunStarted: (@MainActor (UUID, BoardChangeRun) -> Void)?
    /// Board, run, end SHA, commits.
    public var boardChangeRunEnded: (@MainActor (UUID, UUID, String, [String]) -> Void)?
    private var changeRanges: [UUID: (board: UUID, cwd: String, start: String)] = [:]
    private var heldChangeRuns: [UUID: [HeldChangeRun]] = [:]
    private struct HeldChangeRun {
        let run: UUID
        let start: @MainActor () -> Void
    }

    /// Held weakly, in registration order. Observers cannot change what a run returns.
    @ObservationIgnored private var observers: [WeakRunEventObserver] = []
    /// A run's session id, once known: at start when the harness keeps it, else from its answer. The board records it.
    public var onSessionKnown: ((WorkRun, String) -> Void)?
    /// Runs whose pinned session the agent has worked in, so the board has recorded it.
    private var sessionsWritten: Set<UUID> = []
    /// The board's record of the session a run worked in; a task's next run resumes it.
    public var sessionOfRun: ((WorkRun) -> String?)?

    public static let restartReason = "Canvas restarted while it was running"

    /// Per board at launch; the oldest runs are dropped.
    public static let maxRestoredRuns = 200

    let ledger: (any LookupLedger)?
    private let boardMemory: (any BoardMemoryStore)?
    public let registry: HarnessRegistry
    /// Rewritten by `applyDispatchDefaults`. A run started with a choice never touches this.
    private var settings: [HarnessID: HarnessRunSettings]
    /// Per run, never written into `settings`: one person's one-off choice must not become every run's default.
    private var chosenSettings: [UUID: HarnessRunSettings] = [:]
    private var readOnlyRuns: Set<UUID> = []
    /// `nil` reads the shipped cut.
    public var changesProjectCut: (@MainActor () -> Double)?
    /// Outlives `chosenSettings` so a continued task keeps the settings the person approved, not the defaults.
    private var taskSettings: [UUID: HarnessRunSettings] = [:]
    private let runner: Runner
    private let queue = DispatchQueue(label: "com.canvas.lookup", qos: .userInitiated, attributes: .concurrent)

    /// Not an `.answered` observer: every path that closes a run drains this, so no continuation stays parked.
    private var answerWaiters: [UUID: [CheckedContinuation<LookupAnswer?, Never>]] = [:]
    /// The card (Show) that shows a person's run's result; asked once, when the run is created.
    public var resultCard: (@MainActor (WorkRun) -> SurfaceID?)?

    private var waiting: [UUID] = []
    private var tokens: [UUID: ProcessRunner.CancelToken] = [:]
    /// Workflow steps Canvas drives; the person's follow-ups, refinements and yeses never reach them.
    public private(set) var canvasOwnedTasks: Set<UUID> = []

    /// Call before the task's first run starts.
    public func markCanvasOwned(_ taskID: UUID) {
        canvasOwnedTasks.insert(taskID)
    }
    /// Uncapped, unlike `Run.events`, so the every-50 trace keeps its schedule past the cap.
    private var eventCounts: [UUID: Int] = [:]
    /// Lowercased, as the Stop hook reports. Includes orphans closed at init.
    private var ownedRunIDs: Set<String> = []

    /// A harness with no adapter fails with `harnessUnavailable` rather than reaching another agent.
    public init(
        ledger: (any LookupLedger)? = nil,
        settings: [HarnessID: HarnessRunSettings]? = nil,
        registry: HarnessRegistry = .current,
        runner: Runner? = nil
    ) {
        self.ledger = ledger
        self.boardMemory = ledger as? any BoardMemoryStore
        self.registry = registry
        self.settings = settings ?? Dictionary(uniqueKeysWithValues: registry.ids.compactMap { id in
            registry.adapter(for: id).map { (id, $0.defaultRunSettings) }
        })
        self.runner = runner ?? { request, settings, token, permission, onActivity, onRawEvent in
            guard let adapter = registry.adapter(for: request.verb) else {
                return .failure(.harnessUnavailable(request.verb))
            }
            return adapter.run(request, settings: settings, cancellation: token,
                               permissionHandler: permission, onActivity: onActivity, onRawEvent: onRawEvent)
        }
        closeOrphans()
    }

    /// Points the next run to start at what Settings shows; a running run keeps what it started with.
    public func applyDispatchDefaults(_ choices: [HarnessID: DispatchChoice]) {
        for (id, choice) in choices {
            guard let adapter = registry.adapter(for: id) else { continue }
            settings[id] = adapter.settings(from: choice)
        }
    }

    /// The adapter decides which fields it reads.
    private func merged(_ choice: DispatchChoice, verb: LookupVerb) -> HarnessRunSettings? {
        registry.adapter(for: verb)?.settings(from: choice)
    }

    // MARK: - Starting

    /// Journals, then queues. `choice` is the dispatch dialog's pick; `nil` uses the settings-backed defaults.
    @discardableResult
    /// `resumeID` is decided by the adapter in `SessionManager.lookUp`; this only carries it.
    /// `taskID` nil opens a new task; a run of that task already working on the same route is returned instead.
    public func start(
        brief: String, cwd: String, parentSessionID: String?,
        resumeID: String? = nil, forkSessionID: String? = nil,
        scope: ConversationScope,
        verb requestedVerb: LookupVerb? = nil, choice: DispatchChoice? = nil,
        originIslandID: String? = nil, result: ResultDestination = ResultDestination(),
        purpose: WorkRun.Purpose = .person, reader: String? = nil,
        form: DispatchForm? = nil, said: String? = nil,
        presentation: JevAnswers.Presentation? = nil,
        originalRequestBrief: String? = nil, agentBrief: String? = nil,
        runID: UUID = UUID(), lane: TurnLane = .spoken,
        taskID requestedTaskID: UUID? = nil, live: Bool = false, joinedTaskIslands: [String] = []
    ) -> WorkRun {
        // The only place a `Run` is minted, so the one place that can refuse a duplicate dispatch.
        let verb = requestedVerb ?? registry.defaultID
        let adapter = registry.adapter(for: verb)
        // Resolved before minting so the run records what it uses, not a value that can change underneath it.
        let chosen = choice.flatMap { merged($0, verb: verb) } ?? carriedSettings
        carriedSettings = nil
        let dispatched = chosen ?? settings[verb] ?? adapter?.defaultRunSettings ?? HarnessRunSettings()
        let model = dispatched.model
        let effort = dispatched.effort
        let governance: String
        switch adapter?.capabilities.governance ?? .none {
        case .sandbox: governance = "sandbox=\(dispatched.governance ?? "inherit")"
        case .permissionMode: governance = "permission=\(dispatched.governance ?? "inherit")"
        case .none: governance = "governance=none"
        }
        let reasoningEffort = choice.map {
            adapter?.compatibleEffort($0.effort, model: $0.model) ?? .modelDefault
        }
            ?? effort.flatMap(ReasoningEffort.init(rawValue:))
            ?? .modelDefault

        // Task identity, not the brief's words, decides whether this is work already running.
        let taskID = requestedTaskID ?? UUID()
        if let existing = runs.last(where: {
            $0.taskID == taskID && !$0.state.isTerminal
                && $0.verb == verb && $0.model == model && $0.reasoningEffort == reasoningEffort
        }) {
            trace?(
                "lookup NOT started — task=\(taskID.uuidString.lowercased()) already"
                    + " \(existing.state == .running ? "running" : "queued")"
                    + " as run=\(existing.id.uuidString.lowercased()) brief=\(brief.prefix(80))"
            )
            return existing
        }

        var run = WorkRun(id: runID, brief: brief,
                      originalRequestBrief: originalRequestBrief ?? brief,
                      cwd: cwd, parentSessionID: parentSessionID,
                      resumeID: resumeID, forkSessionID: forkSessionID, resumeModel: adapter?.capabilities.resume ?? .none,
                      verb: verb,
                      scope: scope, startedAt: Date(), state: .queued, finishedAt: nil,
                      model: model, reasoningEffort: reasoningEffort,
                      originIslandID: originIslandID, result: result,
                      reader: reader, form: form, said: said, purpose: purpose,
                      agentBrief: agentBrief)
        run.lane = lane
        if model == nil || reasoningEffort == .modelDefault {
            let defaults = HarnessDefaults.read(verb)
            if model == nil { run.effectiveModel = defaults.model }
            if reasoningEffort == .modelDefault { run.effectiveEffort = defaults.effort }
        }
        run.taskID = taskID
        if purpose == .person { run.result.card = resultCard?(run) }
        run.presentation = presentation
        run.joinedTaskIslands = joinedTaskIslands
        openOrJoinTask(taskID, with: run, brief: originalRequestBrief ?? brief, live: live)
        // Ledger first: a crash after this leaves a record the next launch closes with a sentence.
        do {
            try ledger?.recordStarted(scope, runID: run.id, brief: brief, cwd: cwd, parentSessionID: parentSessionID, verb: verb)
        } catch {
            onLedgerError?("lookup not journaled: \(error.localizedDescription)")
        }
        // Keyed by session, not run id: a resident run resumes the board's session and reports that id.
        ownedRunIDs.insert(run.sessionID.lowercased())
        runs.append(run)
        waiting.append(run.id)
        // Merged here, not in `pump`, so a queued run keeps the choice it was made with.
        if let chosen {
            chosenSettings[run.id] = chosen
            taskSettings[taskID] = chosen
        }
        // Traces the merged flags the run went out with, not what the dialog showed.
        trace?("lookup started run=\(run.id.uuidString.lowercased()) verb=\(verb.rawValue)"
               + (purpose == .person ? "" : " purpose=\(purpose.rawValue)")
               + " task=\(taskID.uuidString.lowercased())"
               + " session=\(run.sessionID)"
               + " resume=\(resumeID ?? "none") fork=\(forkSessionID ?? "none") parent=\(parentSessionID ?? "none")"
               + " model=\(model ?? "inherit") effort=\(effort ?? "model-default") \(governance)"
               + " brief=\(brief.prefix(80))")
        TurnLedger.bindRun(run.id, op: TurnLedger.scope?.op ?? TurnTracing.current,
                           part: purpose == .person ? "deep_run" : "deep_run_\(purpose.rawValue)")
        TurnLedger.markRun(run.id, .queued, fields: [
            "run": String(run.id.uuidString.lowercased().prefix(8)), "verb": verb.rawValue,
            "model": model ?? "inherit", "effort": effort ?? "model-default",
        ])
        pump()
        let started = runs.first { $0.id == run.id } ?? run
        if let workingMemory, let boardID = started.scope.boardID {
            workingMemory.upsert(
                boardID: boardID, id: DispatchMemoryEntry.id(runID: started.id),
                text: DispatchMemoryEntry.inFlight(brief: brief, sentAt: started.startedAt, runID: started.id),
                source: DispatchMemoryEntry.source)
        }
        publish(.started(started))
        ProductRunEvents.started(started)
        return started
    }

    private func pump() {
        // No limit on concurrent runs. Held change runs wait in `heldChangeRuns`.
        var position = 0
        while position < waiting.count {
            let runID = waiting[position]
            guard let index = runs.firstIndex(where: { $0.id == runID }), runs[index].state == .queued else {
                waiting.remove(at: position)
                continue
            }
            waiting.remove(at: position)
            let run = runs[index]
            let token = ProcessRunner.CancelToken()
            tokens[runID] = token
            runs[index].state = .running

            // A board replaying a past chat starts no agent; the recorded answer goes through `finish` on the next hop, after `.started`.
            if let recorded = ChatReplayBoards.shared.recordedAnswer(for: run.scope.boardID) {
                trace?("lookup answered from a chat replay run=\(runID.uuidString.lowercased())"
                       + " chars=\(recorded.count) report=\(recorded.hasPrefix("{"))")
                Task { @MainActor [weak self] in
                    self?.finish(runID, result: .success(Self.replayAnswer(recorded)))
                }
            } else {
                launch(runID, token: token, composedBrief: run.agentBrief)
            }
            onRunning?(runs[index])
        }
    }

    /// The first sentence is the spoken summary, the whole text the detail.
    static func replayAnswer(_ recorded: String) -> LookupAnswer {
        let text = recorded.trimmingCharacters(in: .whitespacesAndNewlines)
        // A recorded report goes through the live parser so its units, mode and media survive.
        if text.hasPrefix("{"), let data = text.data(using: .utf8),
           let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           case let .success(answer) = LookupRunner.answer(from: payload, costUSD: nil, sessionID: nil) {
            return answer
        }
        let end = text.firstIndex { ".!?\n".contains($0) }.map { text.index(after: $0) } ?? text.endIndex
        let spoken = String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return LookupAnswer(spoken: spoken.isEmpty ? text : spoken, detail: text,
                            report: LookupRunner.ReportFields(notice: spoken.isEmpty ? text : spoken))
    }

    static func isDefaultWorkspace(_ cwd: String) -> Bool {
        func standard(_ path: String) -> String {
            URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        }
        return !cwd.isEmpty && standard(cwd) == standard(SupportDirectories.defaultWorkspaceDirectory.path)
    }

    /// Default-workspace boards each run in their own folder unless the turn asks for the shared one.
    static func boardFolder(cwd: String, board: UUID?, asked: String) -> String {
        guard isDefaultWorkspace(cwd), let board, !asksForSharedWorkspace(asked) else { return cwd }
        let folder = SupportDirectories.defaultWorkspaceDirectory
            .appendingPathComponent("boards", isDirectory: true)
            .appendingPathComponent(board.uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return cwd
        }
        return folder.path
    }

    static func asksForSharedWorkspace(_ text: String) -> Bool {
        let pattern = #"\b(default|shared|main|common)\s+(work\s?space|folder)\b|\b(other|all|every|previous|earlier)\s+boards?\b|\bacross\s+(all\s+)?boards\b"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    nonisolated static let noProjectNote = """
    This board has no project. The working folder is Bicycle's empty default workspace, not a codebase. \
    Do not list, find or grep files, and do not search the home folder for a project with this name. \
    Answer from what you know and look it up on the web (search and read the primary sources: the \
    project's docs, its repository, its papers), and say where each fact comes from. If the person \
    clearly means a project on this Mac, say that the board has no project folder and ask them to open one.
    """

    /// `composedBrief` nil sends the run's own brief.
    private func launch(_ runID: UUID, token: ProcessRunner.CancelToken, composedBrief: String?) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        guard !runs[index].state.isTerminal, !token.isCancelled else {
            finish(runID, result: .failure(.cancelled))
            return
        }
        if let composedBrief {
            runs[index].deliveredBrief = composedBrief
            trace?("lookup brief composed run=\(runID.uuidString.lowercased()) chars=\(composedBrief.count)")
            writeInFlight(runID)
        }
        let run = runs[index]
        TurnLedger.markRun(runID, .started)
        if AgentBriefLog.full {
            let refine = runs.contains { $0.taskID == run.taskID && $0.id != run.id }
            trace?(AgentBriefLog.lines(run: runID.uuidString.lowercased(),
                                       task: run.taskID.uuidString.lowercased(),
                                       kind: refine ? "refine" : "new", text: composedBrief ?? run.brief))
        }
        let sentBrief = composedBrief ?? run.brief
        let runFolder = Self.boardFolder(cwd: run.cwd, board: run.scope.boardID,
                                         asked: [run.brief, run.said ?? "", composedBrief ?? ""].joined(separator: "\n"))
        if runFolder != run.cwd { trace?("lookup board folder run=\(runID.uuidString.lowercased()) cwd=\(runFolder)") }
        var built = LookupRequest(runID: runID, brief: sentBrief, cwd: runFolder,
                                  parentSessionID: run.parentSessionID,
                                  resumeID: run.resumeID, forkSessionID: run.forkSessionID,
                                  resumeModel: run.resumeModel, verb: run.verb)
        built.noProject = Self.isDefaultWorkspace(run.cwd)
        // The default workspace has no project, so the brief biases toward looking it up.
        if Self.isDefaultWorkspace(run.cwd) {
            trace?("lookup no-project run=\(runID.uuidString.lowercased()) cwd=default-workspace brief=look-up-first")
        }
        built.wantsImages = run.presentation?.wantsImages ?? false
        built.boardID = run.scope.boardID
        built.browserTools = run.scope.boardID.flatMap { browserToolsForBoard?($0) }
        // A folder is added only when it exists and is not the run's own folder.
        if run.purpose == .person {
            // The packages install when a deck is first served.
            built.slidesWorkspace = SlidesRequest.workspace()
            let ownFolder = URL(fileURLWithPath: run.cwd).standardizedFileURL.path
            var added: [String] = []
            let slides = SupportDirectories.slidesDirectory.standardizedFileURL.path
            if FileManager.default.fileExists(atPath: slides), ownFolder != slides { added.append(slides) }
            if let skills = run.verb.userSkillsFolder.map({
                FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent($0, isDirectory: true)
                    .standardizedFileURL.path
            }), FileManager.default.fileExists(atPath: skills), ownFolder != skills, !added.contains(skills) {
                added.append(skills)
            }
            built.addedDirectories += added
            trace?("lookup added-dirs run=\(runID.uuidString.lowercased().prefix(8)) harness=\(run.verb.rawValue)"
                   + " dirs=\(added.isEmpty ? "none" : added.joined(separator: ","))")
        }
        let skills = PresentationSkillRegistry.shared
        // A resumed session of a skill run is its next phase; no skill is picked again.
        let laterPhase = skills.bindNextPhase(run: runID, task: run.taskID).flatMap { $0.id == runID ? nil : $0 }
        var picked = laterPhase != nil ? (skill: skills.general(repo: run.cwd), source: "skill-run")
            : skills.resolve(jev: run.presentation?.skill?.value, confidence: run.presentation?.skill?.confidence,
                             board: run.scope.boardID, taskIslands: run.joinedTaskIslands,
                             anchoredIsland: run.result.amends?.surface, repo: run.cwd)
        if Self.isDefaultWorkspace(run.cwd), picked.skill.subjects.contains(PresentationSkill.codebaseSubject) {
            picked = (skill: skills.general(repo: run.cwd), source: "no-project")
        }
        if let laterPhase {
            Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8)) skill=\(laterPhase.subject.skill)"
                       + " source=skill-run phase=\(laterPhase.phase)")
        } else {
            Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8)) skill=\(picked.skill.tag)"
                   + " source=\(picked.source) jev=\(run.presentation?.skill.map { "\($0.value)@\($0.confidence)" } ?? "none")")
        }
        let owner = laterPhase.flatMap { skills.skill($0.subject.skill.split(separator: "@").first.map(String.init) ?? "",
                                                      repo: run.cwd) } ?? picked.skill
        let doneLine = owner.presentation.prompt("done_line") ?? skills.general(repo: run.cwd).presentation.prompt("done_line")
        var skillBrief: PresentationSkillBrief?
        var codebaseSubject: (UUID, String)?
        if laterPhase == nil, !picked.skill.isGeneral {
            var brief = skills.brief(for: picked.skill, repo: run.cwd)
            if let board = run.scope.boardID, let plan = PullRequestMaterialStore.shared.entry(board: board)?.plan,
               PresentationSkill.normalisedID(plan.skill.id) == PresentationSkill.normalisedID(picked.skill.id) {
                brief.unchecked = plan.uncheckedQuestions
                Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8))"
                           + " unchecked=\(brief.unchecked.count) from paste plan")
            }
            if let board = run.scope.boardID, let entry = PullRequestMaterialStore.shared.entry(board: board),
               run.brief.contains(entry.pr.url) || run.brief.contains(entry.pr.shortName) {
                if let plan = entry.plan,
                   PresentationSkill.normalisedID(plan.skill.id) == PresentationSkill.normalisedID(picked.skill.id),
                   let object = (try? JSONSerialization.jsonObject(with: Data(plan.json.utf8))) as? [String: Any] {
                    brief.firstFields = picked.skill.presentation.deepFirstFields.compactMap { name in
                        guard let value = object[name], JSONSerialization.isValidJSONObject(value),
                              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) else {
                            return nil
                        }
                        return (name, String(decoding: data, as: UTF8.self))
                    }
                }
                if !entry.diff.isEmpty { brief.diff = entry.diff }
                brief.subjectKind = entry.pr.kind.rawValue
                brief.localRepo = Self.localCheckout(of: entry.pr, candidates: [run.cwd])
                skills.claimDeepRun(runID, subject: .init(
                    board: board, subject: entry.pr.shortName,
                    revision: PresentationSkillRegistry.DeepSubject.revision(ofDiff: entry.diff),
                    skill: picked.skill.tag))
                Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8))"
                           + " first_fields=\(brief.firstFields.isEmpty ? "none" : brief.firstFields.map(\.name).joined(separator: ","))"
                           + " diff_chars=\(brief.diff?.count ?? 0) local_repo=\(brief.localRepo ?? "none")")
            }
            if brief.subjectKind == nil, picked.skill.subjects.contains(PresentationSkill.ideaSubject) {
                brief.subjectKind = PresentationSkill.ideaSubject
                if let board = run.scope.boardID, let island = run.presentation?.twoWay {
                    skills.claimDeepRun(runID, subject: .init(board: board, subject: island, revision: "",
                                                              skill: picked.skill.tag))
                }
            }
            if brief.subjectKind == nil, picked.skill.subjects.contains(PresentationSkill.documentSubject) {
                brief.subjectKind = PresentationSkill.documentSubject
                let document = run.scope.boardID.flatMap { DocumentSourceStore.shared.document(board: $0) }
                let depth = run.presentation?.depth.map { "Depth: \($0). Write the plan at this depth, as the skill says." }
                brief.document = [document?.briefLine, depth].compactMap { $0 }.joined(separator: "\n")
                // The privacy guard closes Application Support, so the board's documents and figures folders are added explicitly.
                let runTag = runID.uuidString.lowercased().prefix(8)
                func addReadable(_ folder: String, _ what: String) {
                    let path = URL(fileURLWithPath: folder, isDirectory: true).standardizedFileURL.path
                    guard FileManager.default.fileExists(atPath: path) else { return }
                    if !built.addedDirectories.contains(path) { built.addedDirectories.append(path) }
                    Trace.line("source \(what) readable run=\(runTag) folder=\(path)")
                }
                if let document, !document.reading, let text = document.textPath {
                    addReadable(URL(fileURLWithPath: text).deletingLastPathComponent().path, "text")
                }
                if let first = document?.figures?.first {
                    addReadable(URL(fileURLWithPath: first.path).deletingLastPathComponent().path, "figures")
                }
                Trace.line("source figures attached run=deep count=\(document?.figures?.count ?? 0)"
                           + " id=\(runID.uuidString.lowercased().prefix(8))")
                if let board = run.scope.boardID, let ref = document?.ref {
                    skills.claimDeepRun(runID, subject: .init(board: board, subject: ref, revision: "",
                                                              skill: picked.skill.tag))
                }
                Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8)) document="
                           + (document.map { "\($0.kind) text=\($0.textPath == nil ? "none" : "\($0.characters)")" } ?? "none")
                           + " depth=\(run.presentation?.depth ?? "none")")
            }
            if brief.subjectKind == nil, picked.skill.subjects.contains(PresentationSkill.codebaseSubject) {
                brief.subjectKind = PresentationSkill.codebaseSubject
                let codebase = run.scope.boardID.flatMap { CodebaseSourceStore.shared.codebase(board: $0) }
                let depth = run.presentation?.depth.map { "Depth: \($0). Write the plan at this depth, as the skill says." }
                brief.codebase = [codebase?.briefLine, depth].compactMap { $0 }.joined(separator: "\n")
                if let codebase, let board = run.scope.boardID {
                    codebaseSubject = (board, codebase.subjectKey)
                    skills.claimDeepRun(runID, subject: .init(board: board, subject: codebase.subjectKey,
                                                              revision: "", skill: picked.skill.tag))
                }
                Trace.line("presentation-skills: run=\(runID.uuidString.lowercased().prefix(8)) codebase="
                           + (codebase.map { "\($0.root) entire=\($0.hasEntire)" } ?? "none")
                           + " depth=\(run.presentation?.depth ?? "none")")
            }
            skillBrief = brief
        } else if let subject = run.presentation?.twoWay, GeneralPlanStore.shared.plan(subject: subject) != nil {
            let questions = GeneralPlanStore.shared.checkingQuestions(subject: subject)
            skillBrief = PresentationSkillBrief(skill: picked.skill, methods: [], unchecked: questions)
            GeneralPlanStore.shared.claim(subject: subject, run: runID)
            Trace.line("general plan claimed run=\(runID.uuidString.lowercased().prefix(8)) subject=\(subject)"
                       + " questions=\(questions.count)")
        }
        // The board keeps the paste plan while the run works; the run's plan replaces it when it lands.
        if laterPhase == nil, let board = run.scope.boardID,
           skills.boardContext(board).map({ $0.plan == nil || $0.skill.id != picked.skill.id }) ?? true {
            skills.setBoardContext(picked.skill, plan: nil, board: board)
        }
        if let (board, key) = codebaseSubject { skills.setSubject(key, board: board) }
        // The skill's method and the done line are sections of the brief; the run keeps only the skill as a setting.
        built.presentationSkill = skillBrief?.skill
        built.brief = TaskBrief.withRunSections(built.brief,
                                                method: skillBrief.map { $0.skill.isGeneral ? $0.twoWayBlock : $0.briefBlock },
                                                done: doneLine)
        let runner = self.runner
        var saved = chosenSettings[runID] ?? taskSettings[run.taskID] ?? self.settings[run.verb]
            ?? HarnessRunSettings()
        // See `allowsWrites`.
        let cut = changesProjectCut?() ?? Decide.Thresholds.shipped.changesProjectCut
        let writes = Self.allowsWrites(changesProject: run.presentation?.changesProject, cut: cut,
                                       explains: skillBrief != nil || laterPhase != nil,
                                       approvedBuild: run.presentation?.approvedBuild == true)
        Trace.line("lookup writes run=\(runID.uuidString.lowercased().prefix(8)) allowed=\(writes.allowed ? "yes" : "no")"
                   + " changes_project=\(run.presentation?.changesProject.map { String(format: "%.2f", $0) } ?? "unanswered")"
                   + " cut=\(cut) reason=\(writes.reason)")
        if !writes.allowed {
            saved = readOnly(saved, verb: run.verb, runID: runID)
            if registry.adapter(for: run.verb)?.readOnlyGovernance != nil { readOnlyRuns.insert(runID) }
        }
        built.readOnly = !writes.allowed
        let request = built
        let settings = saved
        // Built here on the main actor; the runner's thread cannot reach main-actor state.
        let asksMidRun = registry.adapter(for: run.verb)?.capabilities.interactiveApprovals == true
        let permission = asksMidRun ? handler(for: run) : nil
        dispatch(runID, request: request, settings: settings, token: token, permission: permission,
                 changes: writes.allowed)
    }

    /// One change run at a time per board, in the folder the run was given; the agent decides whether to use a worktree.
    private func dispatch(_ runID: UUID, request: LookupRequest, settings: HarnessRunSettings,
                          token: ProcessRunner.CancelToken, permission: AgentConversation.PermissionHandler?,
                          changes: Bool) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        guard !runs[index].state.isTerminal, !token.isCancelled else {
            finish(runID, result: .failure(.cancelled))
            return
        }
        let tag = runID.uuidString.lowercased().prefix(8)
        var rangeBoard: UUID?
        if changes, let board = runs[index].scope.boardID, let folder = boardFolder?(board),
           Self.isInside(request.cwd, folder) {
            if let holder = changeRunOnBoard[board], holder != runID {
                heldChangeRuns[board, default: []].append(HeldChangeRun(run: runID, start: { [weak self] in
                    self?.dispatch(runID, request: request, settings: settings, token: token,
                                   permission: permission, changes: changes)
                }))
                trace?("board change run=\(tag) held board=\(board.uuidString.lowercased().prefix(8))"
                       + " behind=\(holder.uuidString.lowercased().prefix(8)) reason=one change run per board")
                return
            }
            changeRunOnBoard[board] = runID
            rangeBoard = board
        }
        let runner = self.runner
        let sent = request
        let changeBoard = rangeBoard
        queue.async { [weak self] in
            // A change run records HEAD at start and end for "show me the diff".
            if let rangeBoard = changeBoard, let start = BoardGit.head(in: sent.cwd) {
                Task { @MainActor in self?.changeRunStarted(runID, board: rangeBoard, cwd: sent.cwd, sha: start) }
            }
            // Taken before the run so its end can say what git shows changed, whatever the agent reports.
            let baseline = WorkTreeSnapshot.baseline(cwd: sent.cwd)
            // The runner reports on its own thread; each line hops to the main actor, in order.
            let result = runner(sent, settings, token, permission, { line in
                Task { @MainActor in self?.note(runID, activity: line) }
            }, { event in
                Task { @MainActor in self?.note(runID, event: event) }
            })
            let measured = baseline.map { WorkTreeSnapshot.measuredFiles(since: $0, cwd: sent.cwd) }
            Task { @MainActor in
                self?.finish(runID, result: result, measured: measured, cwd: sent.cwd)
            }
        }
    }

    private func changeRunStarted(_ runID: UUID, board: UUID, cwd: String, sha: String) {
        changeRanges[runID] = (board, cwd, sha)
        trace?("board change run start sha=\(sha.prefix(12)) run=\(runID.uuidString.lowercased().prefix(8))")
        boardChangeRunStarted?(board, BoardChangeRun(runID: runID, startSHA: sha))
    }

    /// Called from `finish`, so every terminal state ends the range.
    private func changeRunEnded(_ runID: UUID) {
        guard let range = changeRanges.removeValue(forKey: runID) else { return }
        queue.async { [weak self] in
            let end = BoardGit.head(in: range.cwd) ?? range.start
            let commits = BoardGit.commits(in: range.cwd, from: range.start, to: end)
            Task { @MainActor in
                self?.trace?("board change run end sha=\(end.prefix(12)) commits=\(commits.count)"
                             + " run=\(runID.uuidString.lowercased().prefix(8))")
                self?.boardChangeRunEnded?(range.board, runID, end, commits)
            }
        }
    }

    /// Such a run is `.running` but has not reached the runner, so its session has no transcript yet.
    private func isHeldBehindChangeRun(_ runID: UUID) -> Bool {
        heldChangeRuns.values.contains { $0.contains { $0.run == runID } }
    }

    private func releaseChangeRun(_ runID: UUID) {
        for (board, held) in heldChangeRuns where held.contains(where: { $0.run == runID }) {
            let rest = held.filter { $0.run != runID }
            heldChangeRuns[board] = rest.isEmpty ? nil : rest
        }
        guard let board = changeRunOnBoard.first(where: { $0.value == runID })?.key else { return }
        changeRunOnBoard[board] = nil
        guard var held = heldChangeRuns[board], !held.isEmpty else { return }
        let next = held.removeFirst()
        heldChangeRuns[board] = held.isEmpty ? nil : held
        trace?("board change run=\(next.run.uuidString.lowercased().prefix(8)) released"
               + " board=\(board.uuidString.lowercased().prefix(8)) after=\(runID.uuidString.lowercased().prefix(8))")
        next.start()
    }

    /// Symlinks resolved.
    nonisolated static func isInside(_ path: String, _ folder: String) -> Bool {
        guard !path.isEmpty, !folder.isEmpty else { return false }
        func parts(_ p: String) -> [String] {
            URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL
                .resolvingSymlinksInPath().pathComponents
        }
        let root = parts(folder)
        let file = parts(path)
        return file.count >= root.count && Array(file.prefix(root.count)) == root
    }

    /// Whether a run may change files beyond its settings.
    /// An approved build brief may write; Jev `changes_project` at or above `cut` may write, even under a pack;
    /// a pack's explanation or review is read-only; no Jev answer keeps its settings; below `cut` is read-only.
    nonisolated static func allowsWrites(changesProject: Double?, cut: Double,
                                         explains: Bool, approvedBuild: Bool = false) -> (allowed: Bool, reason: String) {
        if approvedBuild { return (true, "approved loop send") }
        if let changesProject, changesProject >= cut {
            return (true, explains ? "change request over explanation" : "change request")
        }
        if explains { return (false, "explanation or review") }
        guard changesProject != nil else { return (true, "no Jev answer; settings unchanged") }
        return (false, "question")
    }

    /// A harness with no read-only governance keeps its settings, and the trace says so.
    private func readOnly(_ settings: HarnessRunSettings, verb: LookupVerb, runID: UUID) -> HarnessRunSettings {
        let tag = runID.uuidString.lowercased().prefix(8)
        guard let governance = registry.adapter(for: verb)?.readOnlyGovernance else {
            trace?("lookup read-only run=\(tag) applied=no reason=harness has no read-only setting")
            return settings
        }
        var settings = settings
        let before = settings.governance ?? "none"
        settings.governance = governance
        trace?("lookup read-only run=\(tag) applied=yes governance=\(governance) was=\(before)")
        return settings
    }

    /// Matches the remote from git config; a worktree's `.git` file points at it.
    nonisolated static func localCheckout(of pr: PullRequestRef, candidates: [String]) -> String? {
        if pr.host == .local { return candidates.first { !$0.isEmpty } }
        let files = FileManager.default
        let wanted = "\(pr.owner)/\(pr.repo)".lowercased()
        for path in candidates where !path.isEmpty {
            let dotGit = URL(fileURLWithPath: path).appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { continue }
            var config = dotGit.appendingPathComponent("config")
            if !isDirectory.boolValue {
                guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                      let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) else { continue }
                let gitdir = URL(fileURLWithPath: line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces),
                                 relativeTo: URL(fileURLWithPath: path, isDirectory: true))
                config = gitdir.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("config")
            }
            guard let text = try? String(contentsOf: config, encoding: .utf8) else { continue }
            let remotes = text.split(separator: "\n").filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix("url") }
            if remotes.contains(where: { line in
                var url = line.lowercased().trimmingCharacters(in: .whitespaces)
                if url.hasSuffix(".git") { url = String(url.dropLast(4)) }
                return url.hasSuffix("/" + wanted) || url.hasSuffix(":" + wanted)
            }) {
                return path
            }
        }
        return nil
    }

    // MARK: - The live feed

    /// Traced as well as stored, so a hung run leaves a record. Internal: `SessionManager` notes permission decisions.
    func note(_ runID: UUID, activity line: String) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        runs[index].activity.append(line)
        if runs[index].activity.count > Self.maxActivityLines {
            runs[index].activity.removeFirst(runs[index].activity.count - Self.maxActivityLines)
        }
        trace?("lookup activity run=\(runID.uuidString.lowercased()) \(line)")
        noteStepInFlight(runID)
    }

    /// A run that has ended is left to `noteInWorkingMemory`.
    private func writeInFlight(_ runID: UUID) {
        guard let workingMemory, let run = runs.first(where: { $0.id == runID }), !run.state.isTerminal,
              let boardID = run.scope.boardID else { return }
        inFlightWrittenAt[runID] = Date()
        let text = DispatchMemoryEntry.inFlight(brief: run.brief, sentAt: run.startedAt, runID: runID,
                                                sentBrief: run.deliveredBrief, latestStep: run.activity.last)
        guard inFlightWrittenText[runID] != text else { return }
        inFlightWrittenText[runID] = text
        workingMemory.upsert(
            boardID: boardID, id: DispatchMemoryEntry.id(runID: runID), text: text,
            source: DispatchMemoryEntry.source)
    }

    /// Written at once, or after `inFlightStepWriteGap`, so the last step is always written.
    private func noteStepInFlight(_ runID: UUID) {
        guard workingMemory != nil else { return }
        let wait = Self.inFlightStepWriteGap - Date().timeIntervalSince(inFlightWrittenAt[runID] ?? .distantPast)
        guard wait > 0 else {
            writeInFlight(runID)
            return
        }
        guard inFlightStepPending.insert(runID).inserted else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.inFlightStepPending.remove(runID)
            self.writeInFlight(runID)
        }
    }

    /// Traced at most once every 50 events; a trace per line would drown `CANVAS_TRACE=1`.
    func note(_ runID: UUID, event: AgentStreamEvent) {
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        if runs[index].events.isEmpty { TurnLedger.markRun(runID, .firstOutput) }
        // The board records a pinned session once the agent has worked in it, so it never offers a fork of a
        // session the harness has not written yet (a queued run, or one held behind the board's change run).
        if runs[index].resumeModel == .pinnedAtStart, event.isAgentWork, sessionsWritten.insert(runID).inserted {
            onSessionKnown?(runs[index], runs[index].sessionID)
        }
        if case let .thinking(text) = event.kind, let bound = TurnLedger.run(runID) {
            TurnLedger.thinking(bound.op, bound.part, text)
        }
        if runs[index].model == nil, let reported = event.model {
            runs[index].effectiveModel = reported
        }
        runs[index].events.append(event)
        if runs[index].events.count > Self.maxEvents {
            runs[index].events.removeFirst(runs[index].events.count - Self.maxEvents)
        }
        let seen = (eventCounts[runID] ?? 0) + 1
        eventCounts[runID] = seen
        if seen % 50 == 0 {
            trace?("lookup event run=\(runID.uuidString.lowercased()) kind=\(caseName(event.kind))")
        }
        publish(.agent(runs[index], event))
    }

    /// The case name only: the payload can carry raw tool input or file content.
    private func caseName(_ kind: AgentStreamEvent.Kind) -> String {
        switch kind {
        case .system: "system"
        case .thinking: "thinking"
        case .text: "text"
        case .toolUse: "toolUse"
        case .toolResult: "toolResult"
        case .permission: "permission"
        case .result: "result"
        case .unknown: "unknown"
        }
    }

    // MARK: - Finishing

    /// An answered run whose result has not reached the voice this long after is `failed` in the turn ledger.
    static let deliveryLimit: TimeInterval = 120

    private func finish(_ runID: UUID, result: Result<LookupAnswer, LookupFailure>,
                        measured: WorkTreeSnapshot.MeasuredFiles? = nil, cwd: String? = nil) {
        defer {
            releaseChangeRun(runID)
            changeRunEnded(runID)
            tokens[runID] = nil
            eventCounts[runID] = nil
            chosenSettings[runID] = nil
            pump()
        }
        guard let index = runs.firstIndex(where: { $0.id == runID }) else { return }
        var run = runs[index]
        // A cancel already closed it; a late result must not reopen it.
        guard !run.state.isTerminal else { return }

        run.finishedAt = Date()
        if let measured {
            let reported: Bool
            let without: String?
            switch result {
            case .success: (reported, without) = (true, nil)
            case let .failure(failure): (reported, without) = (false, failure.spokenReason)
            }
            run.measured = RunMeasurement(place: cwd ?? run.cwd, known: measured.known,
                                          files: measured.files, commits: measured.commits,
                                          tests: RunMeasurement.testCommands(in: run.activity),
                                          reported: reported, endedWithout: without)
            trace?("lookup measured run=\(runID.uuidString.lowercased().prefix(8)) \(run.measured!.traceFields)")
        }
        // Declared before the close below so it runs after it.
        var resumesTask: UUID?
        defer { if let resumesTask { resumeTask(resumesTask) } }
        // The child has exited, so anything it was blocked on is released, `answer(for:)` waiters included.
        defer {
            resumeAnswerWaiters(runID, with: run.state)
            onClosed?(run)
        }
        switch result {
        case let .success(answer):
            run.state = .answered(answer)
            runs[index] = run
            resumesTask = settleTask(after: run, answer: answer)
            record { try ledger?.recordAnswered(run.scope, runID: runID, answer: answer) }
            trace?("lookup answered run=\(runID.uuidString.lowercased()) cost=\(answer.costUSD.map { String($0) } ?? "?") spoken=\(answer.spoken.prefix(80))")
            traceEnded(runID, rule: "answered")
            if let boardID = run.scope.boardID {
                record { try boardMemory?.storeBoardMemories(answer.memories, boardID: boardID, runID: runID) }
                boardRetrieval?.ingest(memories: answer.memories, boardID: boardID)
            }
            noteInWorkingMemory(run, answer: answer)
            if run.resumeModel == .learnedAfterRun, let session = answer.sessionID { onSessionKnown?(run, session) }
            // Answered is not delivered: the run stays open in the ledger until its result reaches the voice.
            TurnLedger.markRun(runID, .firstOutput, fields: ["result": "answered"],
                               deadline: Self.deliveryLimit,
                               deadlineReason: "result_not_delivered_within_\(Int(Self.deliveryLimit))s")
            publish(.answered(run, answer))
            ProductRunEvents.finished(run, outcome: .answered, answer: answer)
        case .failure(.cancelled):
            run.state = .cancelled
            runs[index] = run
            _ = settleTask(after: run, answer: nil)
            record { try ledger?.recordCancelled(run.scope, runID: runID) }
            trace?("lookup cancelled run=\(runID.uuidString.lowercased())")
            traceEnded(runID, rule: "cancelled")
            noteInWorkingMemory(run, answer: nil)
            TurnLedger.markRun(runID, .cancelled, reason: "cancelled")
            publish(.cancelled(run))
            ProductRunEvents.finished(run, outcome: .cancelledOther, failure: .cancelled)
        case let .failure(failure):
            let reason = failure.spokenReason
            run.state = .failed(reason)
            runs[index] = run
            _ = settleTask(after: run, answer: nil)
            record { try ledger?.recordFailed(run.scope, runID: runID, reason: reason) }
            trace?("lookup failed run=\(runID.uuidString.lowercased()) reason=\(reason)")
            if case let .idle(seconds, _) = failure {
                traceEnded(runID, rule: "idle", detail: "silent=\(Int(seconds))s")
            } else if case let .toolStalled(tool, seconds, _) = failure {
                traceEnded(runID, rule: "tool-cap", detail: "tool=\(tool) waited=\(Int(seconds))s")
            } else {
                traceEnded(runID, rule: "failed")
            }
            noteInWorkingMemory(run, answer: nil)
            TurnLedger.markRun(runID, .failed, reason: reason)
            publish(.failed(run, reason))
            let timedOut: Bool
            switch failure {
            case .idle, .toolStalled: timedOut = true
            default: timedOut = false
            }
            ProductRunEvents.finished(run, outcome: timedOut ? .timeout : .failed, failure: failure)
            requestsDroppedByFailure = []
        }
    }

    private func noteInWorkingMemory(_ run: WorkRun, answer: LookupAnswer?) {
        inFlightWrittenAt[run.id] = nil
        inFlightWrittenText[run.id] = nil
        guard let workingMemory, let boardID = run.scope.boardID else { return }
        let id = DispatchMemoryEntry.id(runID: run.id)
        guard let answer else {
            workingMemory.remove(boardID: boardID, id: id)
            return
        }
        workingMemory.upsert(
            boardID: boardID, id: id,
            text: DispatchMemoryEntry.durableBrief(request: run.brief, answer: answer),
            source: DispatchMemoryEntry.source, kind: .agentAnswer)
    }

    /// Names the rule that ended the run, for whoever reads the log afterwards.
    private func traceEnded(_ runID: UUID, rule: String, detail: String? = nil) {
        let suffix = detail.map { " \($0)" } ?? ""
        trace?("lookup ended run=\(runID.uuidString.lowercased()) rule=\(rule)\(suffix)")
    }

    // MARK: - Cancelling

    /// A no-op for a closed run. `byUser` marks the person's own stop for analytics.
    public func cancel(_ runID: UUID, byUser: Bool = false) {
        guard let index = runs.firstIndex(where: { $0.id == runID }), !runs[index].state.isTerminal else { return }
        var run = runs[index]
        run.state = .cancelled
        run.finishedAt = Date()
        runs[index] = run
        _ = settleTask(after: run, answer: nil)
        waiting.removeAll { $0 == runID }
        chosenSettings[runID] = nil
        record { try ledger?.recordCancelled(run.scope, runID: runID) }
        trace?("lookup cancelled run=\(runID.uuidString.lowercased())")
        noteInWorkingMemory(run, answer: nil)
        // Here, not only in `finish`: the runner's late `.cancelled` lands on a terminal run and is not traced.
        traceEnded(runID, rule: "cancelled")
        // After the state is closed, so the runner's `.cancelled` is ignored rather than reported twice.
        tokens[runID]?.cancel()
        // A held change run never reached the runner, so nothing else will close it.
        if isHeldBehindChangeRun(runID) {
            finish(runID, result: .failure(.cancelled))
        }
        TurnLedger.markRun(runID, .cancelled, reason: byUser ? "cancelled_by_user" : "cancelled")
        resumeAnswerWaiters(runID, with: run.state)
        onClosed?(run)
        publish(.cancelled(run))
        ProductRunEvents.finished(run, outcome: byUser ? .cancelledByUser : .cancelledOther)
    }

    /// `nil` for a failed, cancelled or unknown run. Returns at once for a run already finished.
    public func answer(for runID: UUID) async -> LookupAnswer? {
        guard let run = runs.first(where: { $0.id == runID }) else { return nil }
        if run.state.isTerminal {
            if case let .answered(answer) = run.state { return answer }
            return nil
        }
        return await withCheckedContinuation { continuation in
            answerWaiters[runID, default: []].append(continuation)
        }
    }

    private func resumeAnswerWaiters(_ runID: UUID, with state: WorkRun.State) {
        runClosed(runID, cancelled: state == .cancelled)
        guard let waiters = answerWaiters.removeValue(forKey: runID) else { return }
        let answer: LookupAnswer?
        if case let .answered(decided) = state { answer = decided } else { answer = nil }
        for waiter in waiters { waiter.resume(returning: answer) }
    }

    // MARK: - Tasks

    /// An earlier link is kept.
    public func linkBoardTask(_ workTaskID: UUID, to boardTaskID: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == workTaskID }),
              tasks[index].boardTaskID == nil else { return }
        tasks[index].boardTaskID = boardTaskID
    }

    /// A work run (its task belongs to a board task) whose settings allow writes.
    public func canChangeFiles(_ run: WorkRun) -> Bool {
        guard !readOnlyRuns.contains(run.id),
              tasks.first(where: { $0.id == run.taskID })?.boardTaskID != nil else { return false }
        let governance = (chosenSettings[run.id] ?? taskSettings[run.taskID] ?? settings[run.verb])?.governance
        return governance != BackgroundPermissionMode.plan.flagValue
            && governance != CodexSandboxMode.readOnly.flagValue
            && governance != ExternalHarnessRunner.readOnlyGovernance
    }

    public func markResultsToNotepad(_ workTaskID: UUID) {
        guard let index = tasks.firstIndex(where: { $0.id == workTaskID }) else { return }
        tasks[index].resultsToNotepad = true
    }

    private func openOrJoinTask(_ taskID: UUID, with run: WorkRun, brief: String, live: Bool) {
        if let index = tasks.firstIndex(where: { $0.id == taskID }) {
            tasks[index].runs.append(run.id)
            if !tasks[index].isOpen { tasks[index].state = live ? .live : .open }
            return
        }
        tasks.append(WorkTask(id: taskID, brief: brief, runs: [run.id], state: live ? .live : .open,
                              scope: run.scope, verb: run.verb, cwd: run.cwd,
                              openedBy: canvasOwnedTasks.contains(taskID) ? WorkTask.canvas
                                  : run.purpose == .author ? WorkTask.author : WorkTask.person))
    }

    /// Returns the task's id when refinements are waiting, so the caller resumes it once the run is closed.
    private func settleTask(after run: WorkRun, answer: LookupAnswer?) -> UUID? {
        guard let index = tasks.firstIndex(where: { $0.id == run.taskID }) else { return nil }
        // Another run of this task is still working (a reroute): the task is that run's.
        guard !runs.contains(where: { $0.taskID == run.taskID && $0.id != run.id && !$0.state.isTerminal }),
              tasks[index].isOpen else { return nil }
        switch run.state {
        case .answered:
            if !tasks[index].pending.isEmpty { return tasks[index].id }
            if tasks[index].state != .live { tasks[index].state = .done }
        case .failed:
            tasks[index].state = run.stoppedAtLimit ? .timedOut : .failed
            requestsDroppedByFailure = Self.requests(in: tasks[index].pending)
            tasks[index].pending = []
        case .cancelled:
            tasks[index].state = .cancelled
            tasks[index].pending = []
            taskSettings[run.taskID] = nil
        case .queued, .running:
            return nil
        }
        tasks[index].finishedAt = run.finishedAt ?? Date()
        trace?("task \(tasks[index].state.rawValue) task=\(run.taskID.uuidString.lowercased())"
               + " run=\(run.id.uuidString.lowercased())")
        return nil
    }

    /// A refinement continues the task's own session, as the board recorded it.
    /// `fresh` starts a new session for a task whose first run failed before its session existed.
    /// `sameIsland` keeps the resumed run in the last run's working island (an answer to its question).
    private func resumeTask(_ taskID: UUID, keepingRoute: Bool = false, fresh: Bool = false, sameIsland: Bool = false,
                            changesProject: Double? = nil) {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].isOpen,
              let last = runs.last(where: { $0.taskID == taskID }) else { return }
        let task = tasks[index]
        tasks[index].pending = []
        let added = task.pending.compactMap(\.messageToAgent).joined(separator: "\n")
        guard !added.isEmpty else { return }
        let resumes = registry.adapter(for: task.verb)?.capabilities.resume ?? .none
        let session = fresh || resumes == .none ? nil : sessionOfRun?(last)
        // A cold run has no session history, so it is told the request first.
        let brief = session == nil ? "\(task.brief)\n\n\(added)" : added
        // The task's approved settings before any default: the defaults may be broader than what the person approved.
        carriedSettings = chosenSettings[last.id] ?? taskSettings[taskID] ?? (keepingRoute ? HarnessRunSettings(
            model: last.model, effort: last.reasoningEffort.flagValue,
            governance: settings[last.verb]?.governance) : nil)
        let presentation = changesProject.map { score -> JevAnswers.Presentation in
            var answers = JevAnswers.Presentation()
            answers.changesProject = score
            return answers
        }
        let resumed = start(brief: brief, cwd: task.cwd, parentSessionID: nil,
                            resumeID: session, scope: task.scope, verb: task.verb,
                            originIslandID: last.originIslandID,
                            result: ResultDestination(
                                amends: last.result.amends,
                                continues: sameIsland && last.purpose == .person ? WorkRun.workingIslandID(for: last) : nil,
                                hangsOff: WorkRun.workingIslandID(for: last)),
                            purpose: last.purpose, presentation: presentation, originalRequestBrief: brief,
                            lane: last.lane, taskID: taskID)
        trace?("task resumed task=\(taskID.uuidString.lowercased()) run=\(resumed.id.uuidString.lowercased())"
               + " resume=\(session ?? "none")")
        onTaskResumed?(resumed.id)
    }

    /// Never mints a run for a confirmation or a question. A refinement starts one only when nothing of the task is running.
    @discardableResult
    public func send(_ event: TaskEvent, to taskID: UUID) -> TaskEventOutcome {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].isOpen else {
            trace?("task event \(event.name) task=\(taskID.uuidString.lowercased()) outcome=no-open-task")
            return .noOpenTask
        }
        tasks[index].events.append(event)
        let open = runs.last { $0.taskID == taskID && !$0.state.isTerminal }
        let outcome: TaskEventOutcome
        switch event {
        case let .cancel(by):
            for run in runs where run.taskID == taskID && !run.state.isTerminal {
                cancel(run.id, byUser: by == WorkTask.person)
            }
            if let index = tasks.firstIndex(where: { $0.id == taskID }) {
                tasks[index].state = .cancelled
                tasks[index].pending = []
            }
            taskSettings[taskID] = nil
            dropQuestions { $0.taskID == taskID }
            outcome = .cancelled
        case .needsConsent:
            outcome = .recorded
        case .confirm, .refine, .askAgent, .consentAnswer, .consentCondition:
            if let open, open.state == .running,
               registry.adapter(for: open.verb)?.capabilities.acceptsMessagesMidRun == true,
               let message = event.messageToAgent, messenger(open.sessionID, message) {
                outcome = .delivered(runID: open.id)
                if AgentBriefLog.full {
                    trace?(AgentBriefLog.lines(run: open.id.uuidString.lowercased(),
                                               task: taskID.uuidString.lowercased(), kind: "refine", text: message))
                }
            } else if event.resumesTask {
                tasks[index].pending.append(event)
                if let open {
                    outcome = .queued(runID: open.id)
                } else {
                    resumeTask(taskID)
                    let resumed = runs.last { $0.taskID == taskID }
                    outcome = resumed.map { .resumed(runID: $0.id) } ?? .recorded
                }
            } else {
                outcome = .recorded
            }
        }
        trace?("task event \(event.name) task=\(taskID.uuidString.lowercased())"
               + " by=\(Self.describe(event.actor)) outcome=\(Self.describe(outcome))")
        return outcome
    }

    /// Waiting refinements are dropped because the caller already put them in `message`. Nil when nothing started.
    @discardableResult
    public func continueTask(_ taskID: UUID, with message: String, fresh: Bool = false,
                             sameIsland: Bool = false) -> WorkRun? {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].state != .cancelled,
              tasks[index].scope.boardID.map({ boardExists?($0) ?? true }) ?? true,
              !runs.contains(where: { $0.taskID == taskID && !$0.state.isTerminal }) else { return nil }
        let event = TaskEvent.refine(message, by: WorkTask.canvas)
        if !tasks[index].isOpen { tasks[index].state = .open }
        tasks[index].finishedAt = nil
        tasks[index].events.append(event)
        tasks[index].pending = [event]
        resumeTask(taskID, keepingRoute: true, fresh: fresh, sameIsland: sameIsland)
        guard let resumed = runs.last(where: { $0.taskID == taskID }), !resumed.state.isTerminal else {
            return nil
        }
        return resumed
    }

    public func waitingRequests(of taskID: UUID) -> [String] {
        Self.requests(in: tasks.first { $0.id == taskID }?.pending ?? [])
    }

    /// Read while its `.failed` is published, empty otherwise.
    public private(set) var requestsDroppedByFailure: [String] = []

    /// Nil reads as yes.
    public var boardExists: ((UUID) -> Bool)?

    private static func requests(in pending: [TaskEvent]) -> [String] {
        pending.compactMap { event in
            if case let .refine(text, _) = event { return text }
            return event.messageToAgent
        }
    }

    /// A live task counts only while one of its runs is working; between runs a yes has no agent to reach.
    public func openTask(in scope: ConversationScope) -> WorkTask? {
        tasks.last { isOpen($0, in: scope) }
    }

    public func openTask(id: UUID, in scope: ConversationScope) -> WorkTask? {
        tasks.last { $0.id == id && isOpen($0, in: scope) }
    }

    private func isOpen(_ task: WorkTask, in scope: ConversationScope) -> Bool {
        guard task.scope == scope, task.openedBy == WorkTask.person else { return false }
        switch task.state {
        case .open: return true
        case .live: return runs.contains { $0.taskID == task.id && !$0.state.isTerminal }
        case .done, .failed, .timedOut, .cancelled: return false
        }
    }

    /// The person's task that finished last on this board; Jev decides whether a turn refines it.
    public func lastFinishedTask(in scope: ConversationScope) -> WorkTask? {
        tasks.filter { $0.state == .done && $0.scope == scope && $0.openedBy == WorkTask.person }
            .max { ($0.finishedAt ?? .distantPast) < ($1.finishedAt ?? .distantPast) }
    }

    /// Only a `.done` task takes one. `changesProject` is this turn's Jev answer, so writes follow this turn.
    @discardableResult
    public func followUp(_ event: TaskEvent, to taskID: UUID, changesProject: Double? = nil) -> TaskEventOutcome {
        guard let index = tasks.firstIndex(where: { $0.id == taskID }), tasks[index].state == .done,
              event.messageToAgent != nil else { return .noOpenTask }
        tasks[index].state = .open
        tasks[index].finishedAt = nil
        tasks[index].events.append(event)
        tasks[index].pending = [event]
        resumeTask(taskID, changesProject: changesProject)
        guard let resumed = runs.last(where: { $0.taskID == taskID }), !resumed.state.isTerminal else {
            return .recorded
        }
        trace?("task follow-up task=\(taskID.uuidString.lowercased()) run=\(resumed.id.uuidString.lowercased())")
        return .resumed(runID: resumed.id)
    }

    private static func describe(_ actor: WorkTask.Actor) -> String {
        switch actor {
        case let .person(name): "person:\(name)"
        case let .agent(name): "agent:\(name)"
        }
    }

    private static func describe(_ outcome: TaskEventOutcome) -> String {
        switch outcome {
        case let .delivered(runID): "delivered run=\(runID.uuidString.lowercased())"
        case let .queued(runID): "queued run=\(runID.uuidString.lowercased())"
        case let .resumed(runID): "resumed run=\(runID.uuidString.lowercased())"
        case .cancelled: "cancelled"
        case .recorded: "recorded"
        case .noOpenTask: "no-open-task"
        }
    }

    // MARK: - Reading

    /// Includes runs the last launch left open. Keeps Canvas's own agents out of the user's completions.
    public func isCanvasRun(sessionID: String) -> Bool {
        ownedRunIDs.contains(sessionID.lowercased())
    }

    /// A run still open is left alone; the caller cancels those first.
    public func forget(boardID: UUID) {
        runs.removeAll { $0.scope.boardID == boardID && $0.state.isTerminal }
        for task in tasks where task.scope.boardID == boardID && !task.isOpen { taskSettings[task.id] = nil }
        tasks.removeAll { $0.scope.boardID == boardID && !$0.isOpen }
    }

    public func runs(inScopeOf sessionID: String) -> [WorkRun] {
        runs.filter { $0.scope.sessionID == sessionID }
    }

    // MARK: - Launch

    /// Kept in `runs` as failed so the pane shows what was lost.
    private func closeOrphans() {
        guard let ledger else { return }
        let open: [OpenLookup]
        do { open = try ledger.openLookups() } catch {
            onLedgerError?("open lookups could not be read: \(error.localizedDescription)")
            return
        }
        for orphan in open {
            ownedRunIDs.insert(orphan.runID.uuidString.lowercased())
            appendClosed(WorkRun(id: orphan.runID, brief: orphan.brief, cwd: orphan.cwd,
                             parentSessionID: orphan.parentSessionID, verb: orphan.verb, scope: orphan.scope,
                             startedAt: orphan.startedAt, state: .failed(Self.restartReason), finishedAt: Date()))
            record { try ledger.recordFailed(orphan.scope, runID: orphan.runID, reason: Self.restartReason) }
        }
    }

    /// The one writer of `delivered`. Journaled once per run.
    public func markDelivered(_ runID: UUID) {
        guard let index = runs.firstIndex(where: { $0.id == runID }), !runs[index].delivered,
              case .answered = runs[index].state else { return }
        runs[index].delivered = true
        let scope = runs[index].scope
        record { try ledger?.recordDelivered(scope, runID: runID) }
        trace?("lookup delivered run=\(runID.uuidString.lowercased())")
    }

    public func isDelivered(_ runID: UUID) -> Bool {
        runs.first { $0.id == runID }?.delivered ?? false
    }

    /// The person's answered runs on this board whose island has not landed, oldest first.
    public func undelivered(boardID: UUID) -> [(run: WorkRun, answer: LookupAnswer)] {
        runs.compactMap { run in
            guard run.scope.boardID == boardID, run.purpose == .person, !run.delivered,
                  case let .answered(answer) = run.state else { return nil }
            return (run, answer)
        }
    }

    /// A run already in `runs` is skipped, never merged, so repeat calls and `closeOrphans` are safe. Nothing is journaled.
    @discardableResult
    public func restore(_ restored: [ActivityRun]) -> (added: Int, interrupted: Int) {
        var added = 0
        var interrupted = 0
        var answers: [UUID: [UUID: LedgerAnswer]] = [:]
        var restoredBoards: Set<UUID> = []
        for entry in restored.suffix(Self.maxRestoredRuns) {
            guard !runs.contains(where: { $0.id == entry.runID }) else { continue }
            let state: WorkRun.State
            var delivered = false
            switch entry.rule {
            case "answered":
                if answers[entry.boardID] == nil {
                    answers[entry.boardID] = (try? ledger?.answers(boardID: entry.boardID)) ?? [:]
                }
                let stored = answers[entry.boardID]?[entry.runID]
                state = .answered(stored?.answer ?? LookupAnswer(spoken: entry.outcome, detail: entry.outcome))
                delivered = stored?.delivered ?? true
            case "cancelled":
                state = .cancelled
            case "failed", "idle":
                state = .failed(entry.outcome)
            default:
                // No terminal row: Canvas quit while it was running.
                state = .failed(WorkRun.quitReason)
                interrupted += 1
            }
            ownedRunIDs.insert(entry.runID.uuidString.lowercased())
            var run = WorkRun(id: entry.runID, brief: entry.brief, cwd: entry.cwd,
                              parentSessionID: nil, verb: entry.verb,
                              scope: .board(id: entry.boardID, sessionID: entry.sessionID),
                              startedAt: entry.startedAt, state: state, finishedAt: entry.lastAt)
            if let result = entry.result { run.result = result }
            run.delivered = delivered
            appendClosed(run)
            added += 1
            restoredBoards.insert(entry.boardID)
        }
        runs.sort { $0.startedAt < $1.startedAt }
        // A board opened before its runs were restored could not show their questions.
        for boardID in restoredBoards.intersection(questionBoardsLoaded) { reshowQuestions(boardID: boardID) }
        if added > 0 {
            trace?("lookup runs restored added=\(added) interrupted=\(interrupted)")
        }
        return (added: added, interrupted: interrupted)
    }

    /// The ledger has no task ids, so the closed task's id is the run's.
    private func appendClosed(_ run: WorkRun) {
        var run = run
        run.taskID = run.id
        let state: TaskState
        switch run.state {
        case .answered: state = .done
        case .cancelled: state = .cancelled
        case .failed, .queued, .running: state = .failed
        }
        runs.append(run)
        var task = WorkTask(id: run.id, brief: run.brief, runs: [run.id], state: state,
                            scope: run.scope, verb: run.verb, cwd: run.cwd)
        task.finishedAt = run.finishedAt
        tasks.append(task)
    }

    // MARK: - Run events

    public func addObserver(_ observer: any RunEventObserver) {
        observers.append(WeakRunEventObserver(observer))
    }

    private func publish(_ event: RunEvent) {
        for entry in observers {
            entry.observer?.runEvent(event)
        }
    }

    func record(_ write: () throws -> Void) {
        do { try write() } catch { onLedgerError?(error.localizedDescription) }
    }
}

@MainActor
private struct WeakRunEventObserver {
    weak var observer: (any RunEventObserver)?
    init(_ observer: any RunEventObserver) { self.observer = observer }
}
