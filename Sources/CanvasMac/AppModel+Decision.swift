import Base
import Compose
import Decide
import Foundation
import KnowledgeBase
import Stage
import Whiteboard
import Work

// The app side of the Decide pack. The plan is one tool-free call, so the voice never waits for an agent.
// Picks are appended to `.bicycle/decisions.md`; earlier rows are never edited.

extension AppModel {

    var decisionPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.decisionSubject)
    }

    func applyDecisionStep(_ step: Decide.DecisionStep, boardID: UUID, turn: UUID? = nil) {
        let store = DecisionStore.shared
        Self.trace("decision step board=\(boardID.uuidString.prefix(8)) step=\(step.traceName)")
        if step != .offTopic {
            store.update(board: boardID) { session in
                session.otherTurns = 0
                session.lastActivity = Date()
            }
        }
        switch step {
        case let .open(request, by):
            openDecision(request: request, by: by, boardID: boardID)
        case .cancel:
            dropDecision(boardID: boardID, reason: "cancel")
        case .offTopic:
            let session = store.update(board: boardID) { session in
                guard session.isLive, session.phase != .running else { return }
                session.otherTurns += 1
                if session.otherTurns >= DecisionSession.otherTurnLimit { session.paused = true }
            }
            if session?.paused == true {
                Self.trace("decision parked board=\(boardID.uuidString.prefix(8)) reason=turns about something else")
                renderDecisionIsland(boardID: boardID)
            }
        case .runOptions:
            runDecisionOptions(boardID: boardID)
        case let .whatIf(words):
            drawDecisionFlip(boardID: boardID, words: words)
        case .handOff:
            handOffDecision(boardID: boardID)
        case let .pick(option, by, words):
            pickDecision(option: option, by: by, words: words, boardID: boardID)
        case let .changeCriteria(words):
            store.update(board: boardID) { $0.take(step) }
            renderDecisionIsland(boardID: boardID)
            if let pack = decisionPack {
                startDecisionFill(boardID: boardID, pack: pack, refill: true,
                                  reason: "The person changed the criteria, in their words: \"\(words)\"")
            }
        case let .layer(id):
            store.update(board: boardID) { $0.take(step) }
            renderDecisionIsland(boardID: boardID)
            if id == "for-customer" { startDecisionCustomerLayer(boardID: boardID) }
        case .confirmCriteria, .resume:
            store.update(board: boardID) { $0.take(step) }
            renderDecisionIsland(boardID: boardID)
        }
        if let turn { TurnRecords.append(op: turn, Self.decisionOutcome(step, after: store.session(board: boardID))) }
    }

    /// What the step did, on its turn's record; the voice says only this about the case.
    nonisolated static func decisionOutcome(_ step: Decide.DecisionStep, after: DecisionSession?) -> TurnRecord.Outcome {
        func outcome(_ state: String, _ reason: String?) -> TurnRecord.Outcome {
            TurnRecord.Outcome(part: "decision", state: state, reason: reason)
        }
        switch step {
        case .pick:
            guard let picked = after?.picked.flatMap({ after?.option($0) }) else { return outcome("not-picked", nil) }
            return outcome("picked", "option \(picked.id), \(picked.title), is in the decision log")
        case .runOptions:
            return after?.phase == .running ? outcome("running", "each option runs as its own read-only experiment")
                : outcome("not-run", nil)
        case .handOff:
            return after?.phase == .handedOff ? outcome("handed-off", "the pick went to an agent run as its brief")
                : outcome("not-handed-off", nil)
        case .cancel:
            return outcome("dropped", "nothing was picked")
        default:
            return outcome(step.traceName, after.map { "phase: \($0.phase.rawValue)" })
        }
    }

    /// A second open during the first fill changes the request in place. Never while an agent run is prepared.
    func openDecision(request: String, by: DecisionSession.OpenedBy, boardID: UUID) {
        let store = DecisionStore.shared
        if AgentRunStore.shared.session(board: boardID)?.isLive == true {
            Self.trace("decision not opened board=\(boardID.uuidString.prefix(8)) reason=agent run live")
            return
        }
        if let held = store.session(board: boardID) {
            if held.isLive, !held.planReady {
                guard held.request != request else { return }
                store.update(board: boardID, only: held.id) { $0.request = request }
                renderDecisionIsland(boardID: boardID)
                return
            }
            if held.isPreparing { dropDecision(boardID: boardID, reason: "a new decision opened") }
        }
        guard let pack = decisionPack else {
            Self.trace("decision not opened board=\(boardID.uuidString.prefix(8)) reason=no decide pack")
            return
        }
        var forkOf: UUID?
        if by == .fork, let brainstorm = BrainstormStore.shared.session(board: boardID), brainstorm.isPreparing {
            forkOf = brainstorm.id
            BrainstormStore.shared.update(board: boardID, only: brainstorm.id) { $0.paused = true }
            renderBrainstormIsland(boardID: boardID)
            Self.trace("brainstorm parked board=\(boardID.uuidString.prefix(8)) reason=fork handed to decide")
        }
        store.open(board: boardID, request: request, by: by, forkOf: forkOf, contractJSON: pack.contractJSON)
        renderDecisionIsland(boardID: boardID)
        Self.trace("decision opened board=\(boardID.uuidString.prefix(8))"
                   + " island=\(store.session(board: boardID)?.islandID ?? "none") by=\(by.rawValue)")
        startDecisionFill(boardID: boardID, pack: pack, refill: false, reason: nil)
    }

    func dropDecision(boardID: UUID, reason: String) {
        let store = DecisionStore.shared
        guard let session = store.session(board: boardID) else { return }
        store.close(board: boardID)
        if let island = session.islandID {
            let title = "Dropped: " + DecisionIsland.title(session)
            canvasRegistry.coordinator(for: boardID)?.updateDocument(islandID: island, journal: true, title: title) {
                $0.text = DecisionIsland.droppedText(title: title)
            }
        }
        if let workflow = session.workflowID, workflowRunner.workflowID == workflow, workflowRunner.isRunning {
            workflowRunner.stopWorkflow()
        }
        Self.trace("decision closed board=\(boardID.uuidString.prefix(8)) reason=\(reason) nothing picked")
    }

    /// The decision card outlives a quit and comes back in its phase. Experiments the
    /// quit cut off come back ended by it; finished results stay. Work the quit cut off starts again: the fill,
    /// the customer layer, the log row of a pick.
    func decisionBoardOpened(boardID: UUID) {
        let store = DecisionStore.shared
        guard let saved = store.restore(board: boardID) else { return }
        // A card the person deleted is not brought back.
        guard let island = saved.islandID, canvasRegistry.coordinator(for: boardID)?.document[island]?.island != nil else {
            store.close(board: boardID)
            Self.trace("decision not restored board=\(boardID.uuidString.prefix(8)) reason=card gone")
            return
        }
        guard let session = store.update(board: boardID, only: saved.id, { session in
            // Coming back to the board is activity, so the idle limit does not park it at once.
            session.lastActivity = Date()
            session.fillInFlight = false
            session.layerInFlight = nil
            session.endExperimentsByQuit()
        }) else { return }
        let endedByQuit = saved.phase == .running
        Self.trace("decision restored board=\(boardID.uuidString.prefix(8)) id=\(island) phase=\(session.phase.rawValue)"
                   + " plan_ready=\(session.planReady) picked=\(session.picked ?? "none")"
                   + " experiments_ended_by_quit=\(saved.experiments.filter { $0.status == .running }.count)")
        renderDecisionIsland(boardID: boardID)
        guard session.isPreparing, let pack = decisionPack else { return }
        if !session.planReady {
            startDecisionFill(boardID: boardID, pack: pack, refill: false, reason: nil)
        } else if saved.fillInFlight || saved.fillPending
                    || (endedByQuit && session.experiments.contains { $0.status == .done }) {
            startDecisionFill(boardID: boardID, pack: pack, refill: true, reason: endedByQuit
                              ? "The experiments that finished before Bicycle quit returned. Use their results as measured evidence."
                              : nil)
        }
        if saved.layerInFlight == "for-customer" { startDecisionCustomerLayer(boardID: boardID) }
        if session.picked != nil, session.loggedPath == nil, !session.logFailed { logDecision(boardID: boardID) }
    }

    // MARK: The island

    func renderDecisionIsland(boardID: UUID) {
        guard let session = DecisionStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let labels = decisionPack?.presentation.sectionLabels ?? [:]
        let text = DecisionIsland.text(session, labels: labels)
        let title = DecisionIsland.title(session)
        if let island = session.islandID, coordinator.document[island]?.island != nil {
            coordinator.updateDocument(islandID: island, journal: true, title: title) {
                $0.text = text
                $0.status = .complete
            }
            Self.trace("decision island written id=\(island) phase=\(session.phase.rawValue)"
                       + " sections=\(DecisionIsland.sections(session).joined(separator: ","))")
            return
        }
        let island = "decide-" + session.id.uuidString.lowercased().prefix(8)
        let document = IslandDocument(text: text, status: .complete,
                                      source: .authored(jobID: session.id, model: "decide"))
        // A hand-off opens the next skill's island beside the first.
        let brainstormIsland = session.forkOf.flatMap { _ in BrainstormStore.shared.session(board: boardID)?.islandID }
        let parent = brainstormIsland
            ?? coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent
        coordinator.mintIsland(id: island, type: "openui", title: title, document: document, parentIslandID: parent,
                               cause: "decide")
        DecisionStore.shared.update(board: boardID, only: session.id) { $0.islandID = island }
        showNewSkillCard(island, boardID: boardID, on: coordinator)
        Self.trace("decision island minted id=\(island) board=\(boardID.uuidString.prefix(8)) parent=\(parent ?? "none")")
    }

    // MARK: The quick fill, the refill and the customer layer

    static let decisionMaterialCap = 12_000

    /// One runs at a time per board; one asked for meanwhile runs when it lands.
    func startDecisionFill(boardID: UUID, pack: PresentationSkill, refill: Bool, reason: String?) {
        let store = DecisionStore.shared
        guard let session = store.session(board: boardID) else { return }
        if session.fillInFlight {
            store.update(board: boardID, only: session.id) { $0.fillPending = true }
            return
        }
        store.update(board: boardID, only: session.id) { $0.fillInFlight = true; $0.fillPending = false }
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        let sources = pack.presentation.quickSources
        let gitText = sources.contains("git") && !refill ? quickSourceText("git", boardID: boardID) : nil
        let boardText = sources.contains("board") && !refill ? quickSourceText("board", boardID: boardID) : nil
        let readsKB = sources.contains("kb") && !refill
        let role = refill ? "refill" : "quick_fill"
        let instructions = (pack.presentation.prompt(role) ?? pack.presentation.prompt("quick_fill") ?? "")
            + "\n" + pack.planSchemaJSON
        let retryLine = pack.presentation.prompt("quick_fill_not_json")
        let state = refill ? Self.decisionState(session) : nil
        let started = Date()
        let id = session.id
        Task { [weak self] in
            var material = ["Request: " + session.request] + (folder.map { ["Project folder: " + $0] } ?? [])
            if let state { material.append(state) }
            if let reason { material.append(reason) }
            if readsKB, let notes = await Task.detached(operation: {
                AppModel.knowledgeBaseNotes(boardID: boardID, folder: folder)
            }).value, !notes.isEmpty { material.append(notes) }
            if let boardText, !boardText.isEmpty { material.append(boardText) }
            if let gitText, !gitText.isEmpty { material.append(gitText) }
            let message = String(material.joined(separator: "\n\n").prefix(Self.decisionMaterialCap))
            Self.trace("decision \(refill ? "refill" : "fill") started board=\(boardID.uuidString.prefix(8)) chars=\(message.count)")
            var plan: [String: Any]?
            var failure = "no route"
            if let call = await LivePastePlanCall.make(repoPath: folder) {
                for attempt in 0..<2 {
                    let sent = attempt == 0 ? message : [message, retryLine].compactMap { $0 }.joined(separator: "\n\n")
                    do {
                        let reply = try await call(instructions, sent)
                        if let parsed = Self.jsonObject(in: reply), parsed["options"] != nil || parsed["criteria"] != nil {
                            plan = parsed
                            break
                        }
                        failure = "not json"
                    } catch {
                        failure = "call(\(error))"
                    }
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let self else { return }
            let before = store.session(board: boardID)
            let updated = store.update(board: boardID, only: id) { session in
                session.fillInFlight = false
                if let plan {
                    session.apply(plan: plan)
                } else if !session.planReady {
                    session.planFailed = true
                }
                if session.options.count < 2 { session.planFailed = true }
                session.planReady = true
                if session.phase == .criteria, session.criteriaConfirmed, !session.planFailed { session.phase = .compare }
            }
            Self.trace("decision \(refill ? "refill" : "fill") board=\(boardID.uuidString.prefix(8)) ok=\(plan != nil) ms=\(ms)"
                       + (plan == nil ? " reason=\(failure)" : "")
                       + " options=\(updated?.options.count ?? 0) criteria=\(updated?.criteria.count ?? 0)"
                       + " recommended=\(updated?.recommended ?? "none") runnable=\(updated?.runnable ?? false)"
                       + " flip=\(updated?.flip?.hasNumber ?? false)")
            guard let updated else { return }
            self.renderDecisionIsland(boardID: boardID)
            if let line = Self.decisionReadyLine(before: before, after: updated, refill: refill) {
                self.voice.announceMilestone(boardID: boardID, context: line)
            }
            if updated.fillPending { self.startDecisionFill(boardID: boardID, pack: pack, refill: true, reason: nil) }
        }
    }

    static func decisionReadyLine(before: DecisionSession?, after: DecisionSession, refill: Bool) -> String? {
        if !refill {
            if after.planFailed { return "Decide: the options could not be prepared. " + after.nextTask }
            return "Decide: the case and the options are on the island. " + after.nextTask
        }
        if before?.recommended != after.recommended, !after.recommended.isEmpty, after.criteriaConfirmed {
            return "Decide: the table is written again, and the recommendation changed. " + after.nextTask
        }
        if after.criteriaConfirmed { return "Decide: the table is written again. " + after.nextTask }
        return "Decide: the criteria are written again. " + after.nextTask
    }

    static func decisionState(_ session: DecisionSession) -> String {
        var lines = ["The decision so far.", "Question: " + session.question, "Case: " + session.caseSetup]
        lines += session.options.map { "Option \($0.id) \($0.title): \($0.summary) On the case: \($0.onCase) Gives up: \($0.givesUp)" }
        lines.append("Criteria now, ranked:\n" + session.ranked.map {
            "- [\($0.id)] \($0.rank). \($0.name) (source: \($0.sourceKind) \($0.sourceRef))"
        }.joined(separator: "\n"))
        if !session.criteriaNotes.isEmpty {
            lines.append("The person's words about the criteria:\n" + session.criteriaNotes.map { "- \"\($0)\"" }.joined(separator: "\n"))
        }
        if !session.cells.isEmpty {
            lines.append("Scores now:\n" + session.cells.map {
                "- \($0.option) \($0.criterion): \($0.value)" + ($0.measured ? " (measured: \($0.evidence))" : "")
            }.joined(separator: "\n"))
        }
        if !session.experiments.isEmpty {
            lines.append("Experiment results (read-only runs in the project):\n" + session.experiments.map {
                "- \($0.option): " + ($0.status == .failed ? "did not finish" : $0.summary)
            }.joined(separator: "\n"))
        }
        if let option = session.option(session.recommended) {
            lines.append("Recommended now: \(option.id). \(session.recommendedWhy) Gives up: \(session.givesUp)")
        }
        if let flip = session.flip { lines.append("Changes if: " + flip.condition) }
        if let picked = session.picked.flatMap(session.option) { lines.append("The person picked: \(picked.id) \(picked.title).") }
        return lines.joined(separator: "\n")
    }

    func startDecisionCustomerLayer(boardID: UUID) {
        let store = DecisionStore.shared
        guard let session = store.session(board: boardID), session.customerSummary.isEmpty,
              session.layerInFlight == nil else { return }
        guard let layer = PresentationSkill.sharedFile("for-customer") else {
            Self.trace("decision layer not written board=\(boardID.uuidString.prefix(8)) reason=no _layers/for-customer.md")
            return
        }
        store.update(board: boardID, only: session.id) { $0.layerInFlight = "for-customer" }
        renderDecisionIsland(boardID: boardID)
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        let instructions = layer + "\n\nReply with one JSON object only: {\"customer_version\": {\"summary\": \"...\","
            + " \"points\": [\"...\"]}}. Never name a model or a provider."
        let message = Self.decisionState(session)
        let id = session.id
        Task { [weak self] in
            var plan: [String: Any]?
            if let call = await LivePastePlanCall.make(repoPath: folder),
               let reply = try? await call(instructions, message) {
                plan = Self.jsonObject(in: reply)
            }
            guard let self else { return }
            let updated = store.update(board: boardID, only: id) { session in
                session.layerInFlight = nil
                if let plan { session.apply(plan: plan) }
            }
            Self.trace("decision layer for-customer board=\(boardID.uuidString.prefix(8)) ok=\(updated?.customerSummary.isEmpty == false)")
            self.renderDecisionIsland(boardID: boardID)
            if let summary = updated?.customerSummary, !summary.isEmpty {
                self.voice.announceMilestone(boardID: boardID, context: "Decide: the version for the customer is on the"
                                             + " island. Say its point in one sentence: \(summary)")
            }
        }
    }

    // MARK: The experiments

    /// The person said yes to this turn's run, so no plan sheet is shown.
    func runDecisionOptions(boardID: UUID) {
        let store = DecisionStore.shared
        guard let session = store.session(board: boardID), session.experiments.isEmpty, session.picked == nil,
              let pack = decisionPack else { return }
        guard let board = manager.boards.first(where: { $0.id == boardID }), let agent = manager.session(for: board) else {
            Self.trace("decision experiments not started board=\(boardID.uuidString.prefix(8)) reason=no board session")
            return
        }
        let criteria = session.ranked.map { "- \($0.id): \($0.name)" }.joined(separator: "\n")
        var steps: [WorkflowStep] = []
        var experiments: [DecisionSession.Experiment] = []
        for option in session.options where !option.experiment.isEmpty {
            let stepID = "option-" + option.id.lowercased()
            let instruction = pack.presentation.prompt("experiment", filling: [
                "question": session.question, "case": session.caseSetup,
                "option": "\(option.id): \(option.title). \(option.summary)", "experiment": option.experiment,
                "criteria": criteria,
            ]) ?? "Read only. Measure option \(option.id) (\(option.title)): \(option.experiment)"
            steps.append(WorkflowStep(id: stepID, name: "Option \(option.id): \(option.title)", instruction: instruction,
                                      kind: .agent(route: .init()), readOnly: true))
            experiments.append(.init(option: option.id, stepID: stepID))
        }
        guard !steps.isEmpty else { return }
        let recommended = session.option(session.recommended).map { " I recommend \($0.id), \($0.title), until the results say otherwise." } ?? ""
        let question = "The results are on the island. Which option do you pick?" + recommended
        steps.append(WorkflowStep(id: DecisionSession.pickStepID, name: "Pick", instruction: "", kind: .person(question: question)))
        let edges = experiments.map { WorkflowEdge(from: $0.stepID, to: DecisionSession.pickStepID) }
        let plan = WorkflowPlan(name: "Decide: " + session.topic, steps: steps, edges: edges)
        let problems = workflowRunner.start(plan: plan, session: agent, lane: .spoken)
        guard problems.isEmpty else {
            Self.trace("decision experiments not started board=\(boardID.uuidString.prefix(8)) problems=\(problems.joined(separator: "; "))")
            voice.announceMilestone(boardID: boardID, context: "Decide: the options could not run: \(problems.first ?? "")"
                                    + " Say so in one short line. The person can still pick.")
            return
        }
        let workflowID = workflowRunner.workflowID
        store.update(board: boardID, only: session.id) { session in
            session.experiments = experiments
            session.workflowID = workflowID
            session.phase = .running
        }
        Self.trace("decision experiments started board=\(boardID.uuidString.prefix(8)) workflow=\(workflowRunner.workflowID?.uuidString.prefix(8) ?? "none")"
                   + " steps=\(experiments.count) read_only=yes then=pick")
        pendingWorkflowStarted(boardID: boardID)
        renderDecisionIsland(boardID: boardID)
    }

    func decisionWorkflowChanged() {
        guard let workflowID = workflowRunner.workflowID,
              let session = DecisionStore.shared.session(workflow: workflowID) else { return }
        let boardID = session.board
        let states = workflowRunner.steps
        let ended = workflowRunner.outcome != nil
        var changed = false
        let updated = DecisionStore.shared.update(board: boardID, only: session.id) { session in
            for experiment in session.experiments where experiment.status == .running {
                guard let state = states[experiment.stepID] else { continue }
                switch state.status {
                case .done:
                    session.applyExperiment(option: experiment.option, report: state.output)
                    changed = true
                case .failed, .skipped:
                    session.applyExperiment(option: experiment.option, report: nil)
                    changed = true
                default:
                    break
                }
            }
            if ended {
                for experiment in session.experiments where experiment.status == .running {
                    session.applyExperiment(option: experiment.option, report: nil)
                    changed = true
                }
            }
            if session.phase == .running, session.experimentsSettled {
                session.phase = .results
                changed = true
            }
        }
        // A pick made while the experiments ran answers the later person step; it is never asked again.
        if let picked = session.picked, workflowRunner.question?.stepID == DecisionSession.pickStepID {
            workflowRunner.answer("Picked \(picked): \(session.option(picked)?.title ?? "")")
            Self.trace("decision pick step answered with the earlier pick board=\(boardID.uuidString.prefix(8)) option=\(picked)")
        }
        guard let updated, changed else { return }
        Self.trace("decision experiments board=\(boardID.uuidString.prefix(8))"
                   + " done=\(updated.experiments.filter { $0.status == .done }.count)"
                   + " failed=\(updated.experiments.filter { $0.status == .failed }.count) phase=\(updated.phase.rawValue)")
        renderDecisionIsland(boardID: boardID)
        if session.phase == .running, updated.phase == .results, let pack = decisionPack {
            startDecisionFill(boardID: boardID, pack: pack, refill: true, reason: "The experiments returned. Use their"
                              + " results as measured evidence.")
        }
        if updated.picked == nil, workflowRunner.outcome != nil,
           let answer = workflowRunner.steps[DecisionSession.pickStepID]?.output, !answer.isEmpty {
            if let option = updated.matchOption(answer) {
                pickDecision(option: option.id, by: "person", words: answer, boardID: boardID)
            } else {
                Self.trace("decision sheet answer not an option board=\(boardID.uuidString.prefix(8))")
                voice.announceMilestone(boardID: boardID, context: "Decide: the answer on the sheet names no option."
                                        + " Ask which option the person picks, by letter.")
            }
        }
    }

    // MARK: The pick

    func pickDecision(option: String, by: String, words: String, boardID: UUID) {
        let store = DecisionStore.shared
        guard let before = store.session(board: boardID), before.picked == nil, before.option(option) != nil else { return }
        guard let session = store.update(board: boardID, only: before.id, { $0.take(.pick(option: option, by: by, words: words)) })
        else { return }
        Self.trace("decision picked board=\(boardID.uuidString.prefix(8)) option=\(option) by=\(by)"
                   + " recommended=\(session.recommended) workflow_waits=\(before.awaitsPickInWorkflow)")
        if let workflow = session.workflowID, workflowRunner.workflowID == workflow,
           workflowRunner.question?.stepID == DecisionSession.pickStepID {
            let picked = session.option(option)
            workflowRunner.answer("Picked \(option): \(picked?.title ?? "")")
        }
        renderDecisionIsland(boardID: boardID)
        logDecision(boardID: boardID)
        returnDecisionToBrainstorm(session, boardID: boardID)
    }

    /// Off the main actor.
    func logDecision(boardID: UUID) {
        guard let session = DecisionStore.shared.session(board: boardID), let row = DecisionIsland.logRow(session) else { return }
        guard let folder = manager.boards.first(where: { $0.id == boardID })?.cwd, !folder.isEmpty else {
            DecisionStore.shared.update(board: boardID, only: session.id) { $0.logFailed = true }
            Self.trace("decision log not written board=\(boardID.uuidString.prefix(8)) reason=no folder")
            renderDecisionIsland(boardID: boardID)
            return
        }
        let id = session.id
        Task { [weak self] in
            let written = await Task.detached(priority: .utility) { Self.appendDecisionRow(row, folder: folder) }.value
            guard let self else { return }
            DecisionStore.shared.update(board: boardID, only: id) { session in
                session.loggedPath = written
                session.logFailed = written == nil
            }
            Self.trace("decision log " + (written.map { "written path=\($0) bytes=\(row.utf8.count)" } ?? "not written reason=write failed"))
            self.renderDecisionIsland(boardID: boardID)
        }
    }

    nonisolated static func appendDecisionRow(_ row: String, folder: String) -> String? {
        let relative = ".bicycle/decisions.md"
        let manager = FileManager.default
        let root = URL(fileURLWithPath: folder)
        let url = root.appendingPathComponent(relative)
        do {
            try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: url.path) {
                try Data((DecisionIsland.logHeader + row + "\n").utf8).write(to: url, options: .withoutOverwriting)
                return relative
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let prefix = existing.hasSuffix("\n") || existing.isEmpty ? "" : "\n"
            try handle.write(contentsOf: Data((prefix + row + "\n").utf8))
            return relative
        } catch {
            return nil
        }
    }

    func returnDecisionToBrainstorm(_ session: DecisionSession, boardID: UUID) {
        guard session.openedBy == .fork, let forkOf = session.forkOf,
              let picked = session.picked.flatMap(session.option) else { return }
        let decision = BrainstormSession.Decision(what: "\(session.request): \(picked.title)",
                                                  why: "Picked in Decide. Gives up: \(picked.givesUp)", by: "person")
        let back = BrainstormStore.shared.update(board: boardID, only: forkOf) { brainstorm in
            brainstorm.stated.append(decision)
            brainstorm.openForks.removeAll { $0.fork == session.request }
            brainstorm.paused = false
            brainstorm.lastActivity = Date()
        }
        guard let back else { return }
        Self.trace("decision returned to brainstorm board=\(boardID.uuidString.prefix(8)) option=\(picked.id)")
        renderBrainstorm(boardID: boardID)
        voice.announceMilestone(boardID: boardID, context: "Decide: the pick, \(picked.title), is back in the brainstorm"
                                + " as the person's decision. " + back.nextTask)
    }

    // MARK: Where it flips, on the whiteboard

    /// A view where the person moves a number goes on the whiteboard.
    func drawDecisionFlip(boardID: UUID, words: String) {
        guard let session = DecisionStore.shared.session(board: boardID), let flip = session.flip, flip.hasNumber,
              !session.flipDrawn, let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let prefix = "flip-" + session.id.uuidString.prefix(8).lowercased()
        func number(_ value: Double) -> String {
            value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
        }
        let points = flip.points
        var ops: [DrawOperation] = []
        for (index, point) in points.enumerated() {
            var label = "\(number(point.value)) \(flip.unit) → \(point.best)"
            if let title = session.option(point.best)?.title { label += ": " + title }
            if point.value == flip.now { label = "Now · " + label }
            if point.value == flip.at { label = "Changes here · " + label }
            ops.append(DrawOperation(op: DrawOperation.createNode, id: "\(prefix)-\(index)", label: label))
        }
        for index in points.indices.dropLast() {
            ops.append(DrawOperation(op: DrawOperation.connect, label: flip.variable,
                                     from: "\(prefix)-\(index)", to: "\(prefix)-\(index + 1)"))
        }
        let drawPlan = DrawPlanner.plan(ops, in: coordinator.document, layout: LayeredLayout())
        guard !drawPlan.writes.isEmpty, case .applied = coordinator.applyModelWriteBatch(drawPlan.writes) else {
            Self.trace("decision flip not drawn board=\(boardID.uuidString.prefix(8)) skipped=\(drawPlan.skipped.joined(separator: "; "))")
            return
        }
        DecisionStore.shared.update(board: boardID, only: session.id) { $0.flipDrawn = true }
        Self.trace("decision flip drawn board=\(boardID.uuidString.prefix(8)) points=\(points.count) at=\(flip.at.map(number) ?? "none")")
    }

    // MARK: The hand-off

    func handOffDecision(boardID: UUID) {
        guard let session = DecisionStore.shared.session(board: boardID),
              let picked = session.picked.flatMap(session.option) else {
            Self.trace("decision handoff refused board=\(boardID.uuidString.prefix(8)) reason=nothing picked")
            return
        }
        let handoff = Self.decisionHandoff(session, picked: picked)
        DecisionStore.shared.update(board: boardID, only: session.id) { $0.phase = .handedOff }
        renderDecisionIsland(boardID: boardID)
        openAgentRun(request: handoff.request, boardID: boardID, design: handoff)
        let run = AgentRunStore.shared.session(board: boardID)
        DecisionStore.shared.update(board: boardID, only: session.id) { $0.handedOffRun = run?.id }
        Self.trace("decision handoff board=\(boardID.uuidString.prefix(8)) agent_run=\(run?.id.uuidString.prefix(8) ?? "none")"
                   + " option=\(picked.id) decisions_by=person")
    }

    nonisolated static func decisionHandoff(_ session: DecisionSession, picked: DecisionSession.Option) -> BrainstormHandoff {
        let question = session.question.isEmpty ? session.request : session.question
        let goal = "\(question) Picked: \(picked.title). \(picked.summary)"
        let others = session.options.filter { $0.id != picked.id }.map { "Option \($0.id), \($0.title)" }
        var markdown = ["## Decision (picked by the person)", "", "\(question)", "",
                        "Picked: \(picked.id), \(picked.title). \(picked.summary)", "",
                        "Gives up: \(picked.givesUp)", "", "Undo: \(picked.undo)" + (picked.undoWhy.isEmpty ? "" : ", " + picked.undoWhy)]
        if !session.caseSetup.isEmpty { markdown += ["", "## The case", "", session.caseSetup, "", picked.onCase] }
        if !session.criteria.isEmpty {
            markdown += ["", "## Criteria, ranked", ""] + session.ranked.map { criterion in
                "- \(criterion.name): " + (session.cell(picked.id, criterion.id).map { $0.value + ($0.measured ? " (measured)" : "") } ?? "-")
            }
        }
        if let flip = session.flip { markdown += ["", "Changes if: \(flip.condition)"] }
        if let path = session.loggedPath { markdown += ["", "Logged in \(path)."] }
        let why = session.pickedBy == "recommended" ? "The person took the recommendation: " + session.recommendedWhy
            : "The person's pick."
        return BrainstormHandoff(
            request: session.request, goal: goal, designPath: nil, markdown: markdown.joined(separator: "\n"),
            decisions: [BrainstormSession.Decision(what: "Use option \(picked.id): \(picked.title)", why: why, by: "person")],
            settledAsks: [BrainstormSession.fold(question)] + session.options.map { BrainstormSession.fold("which " + $0.title) },
            nonGoals: others.map { "Not \($0)" }, assumptions: session.notVerified, leftToBuilder: [],
            openQuestions: [], openForks: [], fromApproved: true)
    }
}
