import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

// One lookup run becomes one island beside the conversation it answers, streaming while it runs and collapsing once it does.
@MainActor
public final class WorkingIslandDriver {

    public static var pushInterval: TimeInterval { StreamingIslandWriter<AgentRunSource>.pushInterval }

    /// Only a warning, nothing is cancelled: a real build or wide grep can take tens of seconds; `LookupRunner.Options.idleTimeout` (120 s) ends a silent run.
    public static let waitingThreshold: TimeInterval = 60

    /// Short because it is on every id of a long timeline, and unlikely to be a model's block name.
    public static let foldPrefix = "w_"

    /// One second because it is a stopwatch: at two the seconds visibly skip.
    public static let tickInterval: TimeInterval = 1

    /// The fold is computed here: only this driver still has the builder, the run's clock and the step count.
    public struct Handover: Sendable, Equatable {
        public let islandID: String
        public let steps: Int
        public let elapsed: TimeInterval
        public let foldStatements: [String]
        public let foldRootID: String
    }

    private struct RunState {
        let boardID: UUID
        /// Every activity row needs it, and `runFinished` does not have the run's scope.
        let sessionID: String
        let islandID: String
        /// This driver's own clock; `Run.startedAt` is the dispatch moment, which a test cannot move.
        let startedAt: Date
        /// Captured at start: changing a default must not rewrite the account of a running job.
        let model: String?
        let reasoningEffort: ReasoningEffort
        let writer: StreamingIslandWriter<AgentRunSource>
        @MainActor var builder: WorkingDocumentBuilder { writer.source.builder }
        /// Starts at the mint, so a silent run still measures its silence from somewhere real.
        var lastEventAt: Date
        /// When the run's end was written to the ledger; the card may finish later, when its board opens.
        var endedAt: Date?
        /// What is left at any moment is exactly what the agent is waiting on.
        var outstanding: [String: (tool: String, since: Date)] = [:]
        var brief: String = ""
        var summaryBusy = false
        var lastSummaryAt: Date?
        var skillTitled = false
    }

    private let registry: any BoardSurfaces
    /// Read fresh on every finish: Settings writes the file on each keystroke.
    private let authoringEnabled: () -> Bool
    private let clock: () -> Date
    private let scheduler: (TimeInterval, @escaping @MainActor () -> Void) -> Void
    private let trace: @Sendable (String) -> Void

    /// `nil` when the journal would not open; the island still streams but will not survive a relaunch.
    private let activity: (any ActivityRecording)?
    /// Batched behind the document push's throttle, so the ledger and the card move together.
    private var pending: [ActivityAppend] = []

    private var states: [UUID: RunState] = [:]

    /// `nil` (tests, no app) keeps the rule-made titles; called at most once per `summaryInterval` per run.
    public var stepSummarizer: (@Sendable (WorkingDocumentBuilder.SummaryBatch, String) async
                                -> StepSummarizer.Result?)?
    public static let summaryInterval: TimeInterval = 2
    /// A nil answer keeps the parent rules below.
    public var workflowStep: (@MainActor (WorkRun) -> (title: String, parents: [String], label: String)?)?
    private var handovers: [UUID: Handover] = [:]

    public init(
        registry: any BoardSurfaces,
        activity: (any ActivityRecording)? = nil,
        authoringEnabled: @escaping () -> Bool = { false },
        clock: @escaping () -> Date = Date.init,
        scheduler: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = { interval, action in
            Task { @MainActor in
                try? await sleepWithoutStalling(seconds: interval)
                action()
            }
        },
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.registry = registry
        self.activity = activity
        self.authoringEnabled = authoringEnabled
        self.clock = clock
        self.scheduler = scheduler
        self.trace = trace
    }

    /// Taken, not read: exactly one authoring job may write into a working island, and a re-delivered terminal callback must not produce a second.
    public func takeHandover(for runID: UUID) -> Handover? {
        handovers.removeValue(forKey: runID)
    }

    /// A footnote to the answer, kept short: the file count shows only when files were read, the effort only when one was asked for.
    static func foldTitle(elapsed: TimeInterval, steps: Int, files: Int,
                          model: String?, reasoningEffort: ReasoningEffort) -> String {
        var parts = ["Explored", "\(steps) tool call\(steps == 1 ? "" : "s")"]
        if files > 0 { parts.append("\(files) file\(files == 1 ? "" : "s")") }
        parts.append(WorkingDocumentBuilder.clockText(elapsed))
        if let model, !model.isEmpty { parts.append(model) }
        if reasoningEffort != .modelDefault { parts.append("\(reasoningEffort.displayName.lowercased()) reasoning") }
        return parts.joined(separator: " · ")
    }

    public static let quitReason = WorkRun.quitReason

    /// One function, so a restored card is titled exactly as the live one.
    nonisolated static func title(for name: String) -> String { "Working: " + String(name.prefix(48)) }

    /// The route replaces "Working: " so the person sees where the work went while it runs.
    nonisolated static func title(for run: WorkRun) -> String {
        title(harness: run.verb, model: run.model, effort: run.reasoningEffort, name: run.result.name)
    }

    /// A restored card has the harness but no model or effort (`ActivityRun` never stored them).
    nonisolated static func title(harness: LookupVerb?, model: String?, effort: ReasoningEffort,
                      name: String) -> String {
        guard let harness else { return title(for: name) }
        var route = [HarnessRoster.current.displayName(for: harness)]
        if let model, !model.isEmpty { route.append(shortModel(model)) }
        if effort != .modelDefault { route.append(effort.displayName.lowercased()) }
        return route.joined(separator: " · ") + " — " + String(name.prefix(48))
    }

    private nonisolated static func shortModel(_ id: String) -> String {
        let parts = id.split(separator: "-").map(String.init)
        guard parts.count > 1 else { return id }
        let words = parts.filter { $0.contains(where: \.isLetter) }
        return words.last ?? id
    }

    /// The author's own `NEEDS:` question runs down the same lookup path and must drive no island, banner or speech; the ledger and Activity row are still written.
    public nonisolated static func drivesIslands(_ run: WorkRun) -> Bool {
        run.purpose == .person
    }

    public nonisolated static func islandID(for run: WorkRun) -> String {
        WorkRun.workingIslandID(for: run)
    }

    /// True while this driver streams the run into an island.
    public func isTracking(_ runID: UUID) -> Bool { states[runID] != nil }

    /// Builds any run's live working island from its recorded events, whatever skipped it at start.
    public func showOnDemand(_ run: WorkRun) {
        guard !isTracking(run.id) else { return }
        open(run, record: TurnRecords.record(boundTo: run.id), startedAt: run.startedAt, starting: false)
        guard isTracking(run.id) else { return }
        for recorded in run.events { event(run, recorded) }
        switch run.state {
        case .queued, .running: break
        case let .answered(answer): runFinished(run, spoken: answer.spoken, failure: nil)
        case let .failed(reason): runFinished(run, spoken: nil, failure: reason)
        case .cancelled: runFinished(run, spoken: nil, failure: "cancelled")
        }
        trace("working island on demand run=\(run.id.uuidString.lowercased().prefix(8)) replayed=\(run.events.count)"
              + " ended=\(run.state.isTerminal)")
    }

    // MARK: - Start

    /// What the run was born from decides the neighbour (clicked island, focus, then the model's continuation claim); often there is none, and the trace names the rule.
    public func runStarted(_ run: WorkRun) {
        open(run, record: TurnRecords.record(boundTo: run.id), startedAt: nil, starting: true)
    }

    /// The island the run's turn writes: its two-way subject, else the island it amends.
    private nonisolated static func turnIsland(_ record: TurnRecord?) -> String? {
        if let subject = record?.island.twoWaySubject { return subject }
        if case let .amend(address)? = record?.island.placement { return address.surface }
        return nil
    }

    /// `starting`: the run binds as its skill's next phase; a later Show only reads the binding.
    private func open(_ run: WorkRun, record: TurnRecord?, startedAt: Date?, starting: Bool) {
        guard case let .board(boardID, _) = run.scope, let coordinator = registry.surface(for: boardID) else {
            trace("working island: no board for run \(run.id.uuidString.lowercased())")
            return
        }

        // A later phase of a skill run writes into the same card.
        let skillRun = starting ? PresentationSkillRegistry.shared.bindNextPhase(run: run.id, task: run.taskID)
            : PresentationSkillRegistry.shared.skillRun(forRun: run.id)
        let id = Self.islandID(for: run)
        let laterPhase = skillRun.map { $0.id != run.id } ?? false
        let step = workflowStep?(run)
        let stepParents = (step?.parents ?? []).filter { coordinator.document[$0]?.kind == .island }
        let scriptJob = ChatReplayBoards.shared.claimScriptJob(run.id, brief: run.brief)
        let agentName = HarnessRoster.current.displayName(for: run.verb)
        let title = scriptJob ? "\(agentName) — \(ChatReplayBoards.scriptJobTitle)"
            : step?.title ?? skillRun?.cardTitle ?? Self.title(for: run)
        var builder = WorkingDocumentBuilder(title: title)
        if scriptJob {
            builder.setHeadline(ChatReplayBoards.readingLine(agent: agentName))
            trace("guide tour v2 job stage=\"\(ChatReplayBoards.readingLine(agent: agentName))\""
                  + " run=\(run.id.uuidString.lowercased().prefix(8))")
        }
        // A later skill phase, or a run carrying the answer to its task's question, writes into the island it continues.
        if laterPhase || run.result.continues != nil, coordinator.document[id]?.kind == .island {
            continuePhase(run, card: id, title: title, builder: builder, boardID: boardID, on: coordinator)
            return
        }
        // A later run of a task hangs off the task's own island, not the island minted last.
        let (parent, rule): (String?, IslandParentRule)
        if let first = stepParents.first {
            (parent, rule) = (first, .workflow)
        } else if let taskIsland = run.result.hangsOff, coordinator.document[taskIsland]?.kind == .island {
            (parent, rule) = (taskIsland, .task)
        } else if let turnIsland = Self.turnIsland(record), coordinator.document[turnIsland]?.kind == .island {
            (parent, rule) = (turnIsland, .turn)
        } else {
            (parent, rule) = coordinator.parentForNewWorkingIsland(clickedIslandID: run.originIslandID)
        }
        let document = IslandDocument(text: builder.render(), source: .activity(runID: run.id), parentIslandID: parent)

        coordinator.mintIsland(id: id, type: "openui", title: title, document: document, parentIslandID: parent,
                               size: nil, cause: "working_island_\(run.lane.rawValue)")
        if let parent {
            coordinator.addConversationEdge(from: parent, to: id,
                                            label: scriptJob ? "reads the chat" : step?.label ?? run.result.name)
        }
        for other in stepParents.dropFirst() {
            coordinator.addConversationEdge(from: other, to: id, label: step?.label ?? run.result.name)
        }
        let moves = TurnRecord.movesView(record, to: id)
        if moves { coordinator.show(Address(surface: id), takeCamera: true) }

        track(run, island: id, builder: builder, boardID: boardID, startedAt: startedAt)
        // Flushed at once: a crash between the mint and the first event must leave a run with a brief.
        note(run.id, .runStarted(brief: run.brief, verb: run.verb.rawValue, cwd: run.cwd,
                                 parentIslandID: parent, parentRule: rule.rawValue, result: run.result), at: clock())
        flushActivity()
        trace(
            "working island start id=\(id) board=\(boardID.uuidString.prefix(8))"
                + " parent=\(parent ?? "none") rule=\(rule.rawValue) moves_view=\(moves)"
        )
    }

    /// No new card or edge: the skill run's card shows this phase.
    private func continuePhase(_ run: WorkRun, card: String, title: String, builder: WorkingDocumentBuilder,
                               boardID: UUID, on coordinator: any IslandSurface) {
        coordinator.updateDocument(islandID: card, journal: true, title: title) {
            $0.text = builder.render()
            $0.status = .streaming
        }
        coordinator.setMinimized(islandID: card, false)
        track(run, island: card, builder: builder, boardID: boardID)
        note(run.id, .runStarted(brief: run.brief, verb: run.verb.rawValue, cwd: run.cwd,
                                 parentIslandID: nil, parentRule: IslandParentRule.task.rawValue, result: run.result),
             at: clock())
        flushActivity()
        trace("working island phase id=\(card) run=\(run.id.uuidString.lowercased().prefix(8))"
              + " title=\(title) board=\(boardID.uuidString.prefix(8))")
    }

    private func track(_ run: WorkRun, island id: String, builder: WorkingDocumentBuilder, boardID: UUID,
                       startedAt: Date? = nil) {
        let now = clock()
        let writer = StreamingIslandWriter(
            board: boardID, island: id, source: AgentRunSource(builder: builder), surfaces: registry,
            clock: clock, scheduler: scheduler,
            onPushed: { [weak self] text in
                self?.flushActivity()
                self?.trace("working island push id=\(id) bytes=\(text.utf8.count)")
            }
        )
        states[run.id] = RunState(
            boardID: boardID, sessionID: run.scope.sessionID, islandID: id,
            startedAt: startedAt ?? now, model: run.model, reasoningEffort: run.reasoningEffort,
            writer: writer, lastEventAt: now, brief: run.brief
        )
        armTick(run.id)
    }

    // MARK: - The activity ledger

    private func note(_ runID: UUID, _ fact: ActivityFact?, at: Date) {
        guard let fact, let state = states[runID] else { return }
        pending.append(ActivityAppend(
            boardID: state.boardID, sessionID: state.sessionID, runID: runID,
            islandID: state.islandID, at: at, fact: fact
        ))
    }

    private func flushActivity() {
        guard !pending.isEmpty else { return }
        let batch = pending
        pending.removeAll(keepingCapacity: true)
        activity?.record(batch)
    }

    // MARK: - Streaming

    /// A run this driver never minted is dropped silently; `runStarted` already traced why.
    public func event(_ run: WorkRun, _ event: AgentStreamEvent) {
        guard let state = states[run.id] else { return }
        let now = clock()
        // The skill claims its run after the card is minted, so the first event gives the card its title.
        if !state.skillTitled {
            states[run.id]?.skillTitled = true
            if let title = PresentationSkillRegistry.shared.skillRun(forRun: run.id)?.cardTitle {
                state.writer.update { $0.builder.retitle(title) }
                registry.surface(for: state.boardID)?.updateDocument(islandID: state.islandID, journal: false,
                                                                    title: title) { _ in }
                trace("working island titled by skill id=\(state.islandID) title=\(title)")
            }
        }
        let fact = state.writer.update { $0.ingest(AgentRunSource.Event(event: event, at: now)) }
        note(run.id, fact, at: now)
        // Reset here, not at the next tick, or the card says what the agent just did beside "3 s since last activity".
        states[run.id]?.lastEventAt = now
        state.writer.update {
            $0.builder.tick(elapsed: now.timeIntervalSince(state.startedAt), sinceLastActivity: 0)
        }
        scriptJobStage(run, event, state: state)
        // Tracked before the push, so the overdue check is armed before any trailing push.
        track(run.id, event)
        state.writer.pushSoon()
        scheduleSummary(run.id)
    }

    private func scriptJobStage(_ run: WorkRun, _ event: AgentStreamEvent, state: RunState) {
        guard ChatReplayBoards.shared.isScriptJob(run.id) else { return }
        let agent = HarnessRoster.current.displayName(for: run.verb)
        let current = state.writer.update { $0.builder.currentHeadline }
        var next = current ?? ChatReplayBoards.readingLine(agent: agent)
        switch event.kind {
        case let .toolUse(id, name, inputJSON):
            let activity = Self.scriptJobActivity(tool: name, inputJSON: inputJSON)
            state.writer.update { $0.builder.setStepTitle(toolUseID: id, activity.title) }
            if let step = activity.step { scriptStepCalls[id] = step }
            next = activity.title
            trace("chat replay agent tool call title=\"\(activity.title)\" step=\(activity.step.map(String.init) ?? "-")"
                  + " run=\(run.id.uuidString.lowercased().prefix(8))")
        case let .toolResult(id, _, isError):
            if let step = scriptStepCalls.removeValue(forKey: id), !isError {
                next = "Wrote step \(step). Writing the next step"
            } else if current == nil || current == ChatReplayBoards.readingLine(agent: agent) {
                next = ChatReplayBoards.writingScriptLine
            }
        default:
            break
        }
        if let drawing = ChatReplayBoards.shared.scriptJobHeadline { next = drawing }
        guard next != current else { return }
        state.writer.update { $0.builder.setHeadline(next) }
        trace("guide tour v2 job stage=\"\(next)\" run=\(run.id.uuidString.lowercased().prefix(8))")
    }

    private var scriptStepCalls: [String: Int] = [:]

    static func scriptJobActivity(tool: String, inputJSON: String) -> (title: String, step: Int?) {
        let input = (try? JSONSerialization.jsonObject(with: Data(inputJSON.utf8))) as? [String: Any] ?? [:]
        let command: String = {
            if let text = input["command"] as? String { return text }
            if let parts = input["command"] as? [String] { return parts.joined(separator: " ") }
            if let text = input["cmd"] as? String { return text }
            return ""
        }()
        let path = (input["file_path"] as? String) ?? (input["path"] as? String) ?? ""
        let body = command + "\n" + ((input["content"] as? String) ?? "")
        let writesSteps = (command.contains(">>") || !(input["content"] as? String ?? "").isEmpty)
            && (body.contains("steps-") || path.contains("steps-"))
        if writesSteps {
            var steps: [(n: Int, person: String)] = []
            var header = false
            for line in body.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard trimmed.hasPrefix("{"),
                      let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any]
                else { continue }
                if let person = object["person"] as? String {
                    let n = (object["n"] as? Int) ?? Int(object["n"] as? String ?? "") ?? steps.count + 1
                    steps.append((n, person))
                } else if object["title"] != nil {
                    header = true
                }
            }
            if let last = steps.last {
                let person = last.person.trimmingCharacters(in: .whitespacesAndNewlines)
                let short = person.count > 70 ? String(person.prefix(69)) + "…" : person
                return ("Writing step \(last.n): \(short)", last.n)
            }
            return (header ? "Writing the replay outline" : "Writing the replay script", nil)
        }
        if body.contains("bicycle-chat-replay") || path.contains("bicycle-chat-replay") {
            return ("Reading your chat", nil)
        }
        return ("Looking through your chat", nil)
    }

    private func scheduleSummary(_ runID: UUID) {
        guard stepSummarizer != nil, let state = states[runID], !state.summaryBusy else { return }
        states[runID]?.summaryBusy = true
        let wait = state.lastSummaryAt.map { max(0, Self.summaryInterval - clock().timeIntervalSince($0)) }
            ?? Self.summaryInterval / 2
        scheduler(wait) { [weak self] in self?.summarize(runID) }
    }

    private func summarize(_ runID: UUID) {
        guard let summarizer = stepSummarizer, let state = states[runID] else { return }
        guard let batch = state.writer.update({ $0.builder.takeSummaryBatch() }) else {
            states[runID]?.summaryBusy = false
            return
        }
        states[runID]?.lastSummaryAt = clock()
        let brief = state.brief
        Task { @MainActor [weak self] in
            let result = await summarizer(batch, brief)
            guard let self, let current = self.states[runID] else { return }
            if let result {
                current.writer.update {
                    $0.builder.applySummaries(result.titles, foundSoFar: result.foundSoFar,
                                              agentSpokeInBatch: batch.agentText != nil)
                }
                current.writer.pushSoon()
            }
            self.states[runID]?.summaryBusy = false
            self.states[runID]?.lastSummaryAt = self.clock()
            // Steps that arrived while the call was out go in the next one.
            self.scheduleSummary(runID)
        }
    }

    /// One-shot and re-armed by `tick`, because the `scheduler` seam is one-shot.
    private func armTick(_ runID: UUID) {
        scheduler(Self.tickInterval) { [weak self] in self?.tick(runID) }
    }

    /// A finished or ended run's clock stops.
    private func tick(_ runID: UUID) {
        guard let state = states[runID], state.endedAt == nil else { return }
        let now = clock()
        state.writer.update {
            $0.builder.tick(
                elapsed: now.timeIntervalSince(state.startedAt),
                sinceLastActivity: now.timeIntervalSince(state.lastEventAt)
            )
        }
        state.writer.pushSoon()
        armTick(runID)
    }

    /// One timer per call because the `scheduler` seam is one-shot; the check re-verifies the clock, so an early fire reports nothing.
    private func track(_ runID: UUID, _ event: AgentStreamEvent) {
        switch event.kind {
        case let .toolUse(id, name, _):
            guard !id.isEmpty else { return }
            let since = clock()
            states[runID]?.outstanding[id] = (tool: name, since: since)
            scheduler(Self.waitingThreshold) { [weak self] in
                self?.checkWaiting(runID, toolUseID: id)
            }
        case let .toolResult(toolUseID, _, _):
            states[runID]?.outstanding[toolUseID] = nil
        default:
            break
        }
    }

    private func checkWaiting(_ runID: UUID, toolUseID: String) {
        guard let state = states[runID], let call = state.outstanding[toolUseID] else { return }
        let waited = clock().timeIntervalSince(call.since)
        guard waited >= Self.waitingThreshold else { return }
        let fact = state.writer.update {
            $0.builder.note(waitingOn: toolUseID, tool: call.tool, seconds: Int(Self.waitingThreshold))
        }
        note(runID, fact, at: clock())
        trace(
            "lookup tool waiting run=\(runID.uuidString.lowercased()) tool=\(call.tool) for=\(Int(waited))s"
        )
        state.writer.pushSoon()
    }

    // MARK: - Finish

    /// An answered run an author follows folds its timeline and stays open for the author; otherwise it collapses
    /// with a Status callout. `authorFollows` and `answerOn` are the caller's decision on where the result goes.
    public func runFinished(_ run: WorkRun, spoken: String?, failure: String?, authorFollows: Bool = false,
                            answerOn: Address? = nil) {
        recordEnd(run, spoken: spoken, failure: failure)
        guard let state = states.removeValue(forKey: run.id) else { return }
        // Nothing reaches the card through this run's writer after this
        // call, so a trailing push still armed finds nothing to do.
        defer { state.writer.close() }
        // Backstop: the result owner holds an answer until its board opens.
        guard let coordinator = registry.surface(for: state.boardID) else {
            trace("working island finish refused id=\(state.islandID) reason=board not open")
            return
        }

        state.writer.flush()

        if failure == nil, authorFollows, authoringEnabled() {
            let elapsed = (state.endedAt ?? clock()).timeIntervalSince(state.startedAt)
            let steps = state.builder.stepCount
            let fold = state.builder.renderFolded(
                prefix: Self.foldPrefix,
                title: Self.foldTitle(elapsed: elapsed, steps: steps, files: state.builder.fileCount,
                                      model: state.model, reasoningEffort: state.reasoningEffort)
            )
            // Show what the agent already found under the fold while authoring runs, not a blank card.
            coordinator.updateDocument(islandID: state.islandID, journal: true, title: nil) {
                $0.text = WorkingDocumentBuilder.combine(
                    document: state.builder.seedDocument(prefix: Self.foldPrefix), fold: fold
                )
                $0.status = .complete
                $0.spoken = spoken
            }
            handovers[run.id] = Handover(
                islandID: state.islandID, steps: steps, elapsed: elapsed,
                foldStatements: fold.statements, foldRootID: fold.rootID
            )
            trace(
                "working island handover id=\(state.islandID) steps=\(steps) elapsed=\(Int(elapsed.rounded()))s"
            )
            return
        }

        var builder = state.builder
        builder.finish(spoken: spoken, failure: failure, answerOn: answerOn)
        let text = builder.render()
        coordinator.updateDocument(islandID: state.islandID, journal: true, title: nil) {
            $0.text = text
            $0.status = failure.map { IslandDocument.Status.failed(reason: $0) } ?? .complete
            $0.spoken = spoken
        }
        coordinator.setMinimized(islandID: state.islandID, true)
        trace("working island finish id=\(state.islandID) failed=\(failure != nil)")
    }

    /// Writes how the run ended, once, even while its card waits for its board to open: a quit cannot lose it.
    public func recordEnd(_ run: WorkRun, spoken: String?, failure: String? = nil) {
        guard let state = states[run.id], state.endedAt == nil else { return }
        states[run.id]?.endedAt = clock()
        pending.append(ActivityAppend(
            boardID: state.boardID, sessionID: state.sessionID, runID: run.id,
            islandID: state.islandID, at: clock(),
            fact: .runEnded(rule: Self.endRule(run, failure: failure),
                            text: String((failure ?? spoken ?? "").prefix(WorkingDocumentBuilder.maxFoundSoFarLength)))
        ))
        flushActivity()
    }

    /// `idle` arrives only as a sentence, matched against `LookupFailure.idle`'s wording; a wording change degrades to `failed`, never a wrong rule.
    static func endRule(_ run: WorkRun, failure: String?) -> String {
        switch run.state {
        case .answered: return "answered"
        case .cancelled: return "cancelled"
        case .queued, .running, .failed:
            if let failure, failure.hasPrefix("it went quiet for") { return "idle" }
            return failure == nil ? "answered" : "failed"
        }
    }

    // MARK: - Restore

    /// Fails each card a quit or a closed board left streaming with no live run. An answered run's card is finished
    /// by its delivery. Its own write is journaled, so each card is rebuilt once.
    @discardableResult
    public func restore(boardID: UUID) -> (runs: Int, interrupted: Int) {
        guard let activity, let coordinator = registry.surface(for: boardID) else { return (0, 0) }
        var restored = 0
        var interrupted = 0
        for run in activity.runs(boardID: boardID) {
            guard states[run.runID] == nil, run.rule != "answered",
                  coordinator.document[run.islandID]?.island?.document?.status == .streaming
            else { continue }
            var builder = WorkingDocumentBuilder(title: Self.title(
                harness: run.verb, model: nil, effort: .modelDefault, name: run.result?.name ?? run.brief))
            for record in activity.events(runID: run.runID) {
                builder.ingest(fact: record.fact, now: record.at)
            }
            // Zero, not wall-clock time: the card records a finished thing.
            builder.tick(elapsed: run.lastAt.timeIntervalSince(run.startedAt), sinceLastActivity: 0)
            let reason = run.isTerminal ? run.outcome : Self.quitReason
            builder.finish(spoken: nil, failure: reason, now: run.lastAt)
            if !run.isTerminal { interrupted += 1 }
            restored += 1

            let text = builder.render(now: run.lastAt)
            coordinator.updateDocument(islandID: run.islandID, journal: true, title: nil) {
                $0.text = text
                $0.status = .failed(reason: reason)
                $0.spoken = nil
            }
            coordinator.setMinimized(islandID: run.islandID, true)
        }
        trace(
            "activity restored board=\(boardID.uuidString.prefix(8))"
                + " runs=\(restored) interrupted=\(interrupted)"
        )
        return (restored, interrupted)
    }
}
