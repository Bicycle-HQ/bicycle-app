import Base
import Compose
import Decide
import KnowledgeBase
import Runtime
import Work
import Foundation

// The app side of the agent run question loop. Every step is idempotent: applied twice, it changes nothing the second time.

extension AppModel {

    var agentRunPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.workRequestSubject)
    }

    func applyAgentRunStep(_ step: Decide.AgentRunStep, boardID: UUID, turn: UUID? = nil) {
        let store = AgentRunStore.shared
        let before = store.session(board: boardID)
        Self.trace("agent run step board=\(boardID.uuidString.prefix(8)) step=\(step.traceName)")
        // Any step but a turn about something else counts as activity on the run.
        switch step {
        case .offTopic: break
        case .otherWork, .replace:
            store.update(board: boardID) { run in
                run.otherTurns = 0
                run.lastActivity = Date()
            }
        default:
            store.update(board: boardID) { run in
                run.otherTurns = 0
                run.lastActivity = Date()
                run.pendingRequest = nil
                if case .wait = step {} else { run.waiting = false }
            }
        }
        switch step {
        case let .open(request):
            openAgentRun(request: request, boardID: boardID, turn: turn)
        case let .replace(request):
            dropAgentRun(boardID: boardID, reason: "replaced by new work")
            openAgentRun(request: request, boardID: boardID, turn: turn)
        case .offTopic:
            let run = store.update(board: boardID) { run in
                guard run.isLive else { return }
                run.otherTurns += 1
                if run.otherTurns >= AgentRunSession.otherTurnLimit { run.paused = true }
            }
            if run?.paused == true {
                Self.trace("agent run parked board=\(boardID.uuidString.prefix(8)) reason=\(AgentRunSession.otherTurnLimit)"
                           + " turns about something else")
                renderAgentRunIsland(boardID: boardID)
            }
        case let .otherWork(request):
            store.update(board: boardID) { $0.pendingRequest = request }
        case .keep:
            Self.trace("agent run kept board=\(boardID.uuidString.prefix(8)) over other work")
        case .resume:
            store.update(board: boardID) { run in
                run.paused = false
                run.askedAt = Date()
                run.advance()
            }
            renderAgentRunIsland(boardID: boardID)
        case let .answer(question, words, recommended, channel):
            // A spoken answer and a click or typed answer on the form take this one path.
            let before = store.session(board: boardID)
            let run = store.update(board: boardID) { run in
                run.record(question, words: words, recommended: recommended, via: channel)
            }
            Self.trace("agent run answer board=\(boardID.uuidString.prefix(8)) question=\(question ?? "asked")"
                       + " via=\(channel.rawValue) recommended=\(recommended) next=\(run?.askedID ?? "none")"
                       + " self_fill=\(run?.selfFill ?? false) phase=\(run?.phase.rawValue ?? "-")")
            renderAgentRunIsland(boardID: boardID)
            sendOnceStartIsSettled(before: before, after: run, boardID: boardID)
        case .askNext:
            store.update(board: boardID) { $0.selfFill = false }
            Self.trace("agent run ask next board=\(boardID.uuidString.prefix(8)) self_fill=false")
            renderAgentRunIsland(boardID: boardID)
        case .fillMyself:
            store.update(board: boardID) { $0.selfFill = true }
            Self.trace("agent run self-fill board=\(boardID.uuidString.prefix(8)) by=words")
            renderAgentRunIsland(boardID: boardID)
        case let .park(question):
            store.update(board: boardID) { run in
                run.park(question)
                Self.advanceAgentRun(&run)
            }
            renderAgentRunIsland(boardID: boardID)
        case .stressTest:
            store.update(board: boardID) { run in
                run.stressTest = true
                if run.phase == .shape || run.phase == .dispatch, run.nextQuestion != nil { run.phase = .sharpen }
                Self.advanceAgentRun(&run)
            }
            renderAgentRunIsland(boardID: boardID)
        case let .parkIdea(words):
            store.update(board: boardID) { $0.parkIdea(words) }
            renderAgentRunIsland(boardID: boardID)
        case let .note(words):
            store.update(board: boardID) { run in
                guard run.stated.last?.what != words else { return }
                run.stated.append(AgentRunSession.Decision(what: words, by: "person"))
            }
            renderAgentRunIsland(boardID: boardID)
        case let .later(question, words):
            let run = store.update(board: boardID) { run in
                run.heardLater(question, words: words)
                if run.phase == .shape { run.phase = .sharpen }
                Self.advanceAgentRun(&run)
            }
            Self.trace("agent run later words board=\(boardID.uuidString.prefix(8)) question=\(question)"
                       + " chars=\(words.count) asked=\(run?.askedID ?? "none")")
            renderAgentRunIsland(boardID: boardID)
        case .cancel:
            dropAgentRun(boardID: boardID, reason: "cancel")
        case let .go(from):
            // Only while the run is still where the turn saw it, so a turn staged twice moves it once.
            let agent = agentRunAgentName(boardID: boardID)
            store.update(board: boardID) { run in
                guard run.phase == from, from == .sharpen || from == .shape || from == .understand else { return }
                // A field with typed text and no answer takes that text; the rest take their recommendations.
                run.takeDrafts()
                run.takeRecommendations()
                run.askedID = nil
                run.phase = .dispatch
                run.agent = agent
                run.askedAt = Date()
            }
            renderAgentRunIsland(boardID: boardID)
        case let .wait(answer):
            let run = store.update(board: boardID) { $0.hold(answer) }
            Self.trace("agent run wait board=\(boardID.uuidString.prefix(8)) answer=\(answer?.id ?? (answer == nil ? "none" : "asked"))"
                       + " phase=\(run?.phase.rawValue ?? "-")")
            renderAgentRunIsland(boardID: boardID)
        case .sendPending:
            // With no project folder the chooser opens; a cancel sends nothing.
            let run = store.update(board: boardID) { $0.sendPending = true }
            Self.trace("agent run send pending board=\(boardID.uuidString.prefix(8))"
                       + " reason=\(run?.planReady == false ? "plan-not-ready" : "asks-first")")
            renderAgentRunIsland(boardID: boardID)
            if let run, run.planReady, run.needsProjectFolder { chooseLoopProjectFolder(boardID: boardID) }
        case let .dispatched(explainBack):
            // Open questions take Bicycle's picks; the builder check never holds the send.
            let agent = agentRunAgentName(boardID: boardID)
            store.update(board: boardID) { run in
                guard run.isPreparing, run.planReady else { return }
                run.takeAllForSend()
                run.askedID = nil
                run.agent = agent
                run.explainBack = explainBack
                run.phase = .sent
                // The send's turn id becomes the task id of the run it starts; the card binds to that run.
                run.workTaskID = turn
            }
            renderAgentRunIsland(boardID: boardID)
            sealAgentRunDoc(boardID: boardID)
            Self.trace("agent run sent to the dispatch sheet board=\(boardID.uuidString.prefix(8))"
                       + " explain_back=\(explainBack.isEmpty ? "none" : "given")"
                       + " builder_check=\(AgentRunStore.shared.session(board: boardID)?.builderCheck.status.rawValue ?? "none")")
        }
        if let after = store.session(board: boardID), after.id == before?.id, after.pickedProjectFolder(since: before) {
            chooseLoopProjectFolder(boardID: boardID)
        }
        askNewAppIfEmpty(boardID: boardID)
        startAgentRunBuilderCheckIfDue(boardID: boardID)
        if let turn {
            TurnRecords.append(op: turn, Self.agentRunOutcome(step, before: before, after: store.session(board: boardID)))
        }
    }

    /// What the step did, on its turn's record; the voice says only this about the card.
    nonisolated static func agentRunOutcome(_ step: Decide.AgentRunStep, before: AgentRunSession?,
                                            after: AgentRunSession?) -> TurnRecord.Outcome {
        func outcome(_ state: String, _ reason: String?) -> TurnRecord.Outcome {
            TurnRecord.Outcome(part: "agent-run", state: state, reason: reason)
        }
        switch step {
        case .dispatched:
            guard let after, after.phase == .sent else { return outcome("not-sent", "the plan is not ready") }
            return outcome("sent", "sent to " + (after.agent.isEmpty ? "the agent" : after.agent)
                           + picksLine(before?.openForSend ?? []))
        case .sendPending:
            return outcome("send-waits", after?.planReady == false ? "it goes once the plan is written"
                           : "it goes once a project folder is picked")
        case .go:
            return outcome("picks-taken", "Bicycle's picks fill the open questions; nothing is sent yet")
        case .cancel, .replace:
            return outcome("dropped", "nothing was sent")
        default:
            return outcome(step.traceName, loopState(after))
        }
    }

    /// A second open while the plan is still being written changes the request in place instead of orphaning the island.
    func openAgentRun(request: String, boardID: UUID, design: BrainstormHandoff? = nil, turn: UUID? = nil) {
        let store = AgentRunStore.shared
        if let held = store.session(board: boardID) {
            if held.isLive {
                guard !held.planReady, held.request != request else { return }
                store.update(board: boardID, only: held.id) { $0.request = request }
                renderAgentRunIsland(boardID: boardID)
                return
            }
            if held.isPreparing { dropAgentRun(boardID: boardID, reason: "a new run opened") }
        }
        guard let pack = agentRunPack else {
            Self.trace("agent run not opened board=\(boardID.uuidString.prefix(8)) reason=no agent-run pack")
            return
        }
        var session = store.open(board: boardID, request: request, contractJSON: pack.contractJSON)
        // The loop's question counts come from the settings.
        let limits = Self.loopLimits()
        store.update(board: boardID, only: session.id) { run in
            run.questionCap = limits.cap
            run.enoughAfter = limits.enoughAfter
            run.openedOn = turn
        }
        session.questionCap = limits.cap
        session.enoughAfter = limits.enoughAfter
        session.openedOn = turn
        if let design {
            // A brainstorm hand-off dispatches at once with the brainstorm's brief and asks no questions.
            store.update(board: boardID, only: session.id) { run in
                run.design = design
                run.sendPending = true
            }
            session.design = design
            session.sendPending = true
            Self.trace("agent run from design board=\(boardID.uuidString.prefix(8)) path=\(design.designPath ?? "none")"
                       + " settled=\(design.settledAsks.count) approved=\(design.fromApproved) dispatch=at-once")
        }
        renderAgentRunIsland(boardID: boardID)
        startAgentRunPlan(session, pack: pack, boardID: boardID)
        startAgentRunGraphSearch(session, boardID: boardID)
    }

    func dropAgentRun(boardID: UUID, reason: String) {
        let store = AgentRunStore.shared
        guard let run = store.session(board: boardID) else { return }
        dropAgentRunBuilderCheck(boardID: boardID, reason: "phase-over")
        store.close(board: boardID)
        if let island = run.islandID {
            canvasRegistry.coordinator(for: boardID)?.updateDocument(
                islandID: island, journal: true, title: "Dropped: " + AgentRunIsland.title(run)) {
                    $0.text = AgentRunIsland.droppedText(title: "Dropped: " + AgentRunIsland.title(run))
                }
        }
        Self.trace("agent run closed board=\(boardID.uuidString.prefix(8)) reason=\(reason) nothing sent")
    }

    /// The live card is drawn again from the run record, which may have ended while the board was closed. Any other
    /// agent-run island on the board shows it was dropped.
    func agentRunBoardOpened(boardID: UUID) {
        resumeSavedAgentRun(boardID: boardID)
        renderAgentRunIsland(boardID: boardID)
        guard let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let live = AgentRunStore.shared.session(board: boardID)?.islandID
        for object in coordinator.document.objects.values
        where object.id.hasPrefix("agentrun-") && object.id != live {
            guard let document = object.island?.document,
                  !document.text.contains(AgentRunIsland.droppedLine) else { continue }
            let title = object.label ?? "Agent run"
            coordinator.updateDocument(islandID: object.id, journal: true) {
                $0.text = AgentRunIsland.droppedText(title: title)
                $0.status = .complete
            }
            Self.trace("agent run island marked dropped id=\(object.id) board=\(boardID.uuidString.prefix(8))")
        }
    }

    /// The board's run outlives a quit. It comes back in its phase; work the quit cut
    /// off starts again: the plan call, a pending send, the end of a run that finished while Bicycle was closed.
    private func resumeSavedAgentRun(boardID: UUID) {
        let store = AgentRunStore.shared
        guard let saved = store.restore(board: boardID) else { return }
        // A card the person deleted is not brought back.
        guard let island = saved.islandID, canvasRegistry.coordinator(for: boardID)?.document[island]?.island != nil else {
            store.close(board: boardID)
            Self.trace("agent run not restored board=\(boardID.uuidString.prefix(8)) reason=card gone")
            return
        }
        let unbound = saved.phase == .sent && saved.workRunID == nil
        guard let run = store.update(board: boardID, only: saved.id, { run in
            // Coming back to the board is activity, so the idle limit does not park it at once.
            run.lastActivity = Date()
            run.askedAt = Date()
            // The quit ended its builder check; it runs again when due.
            if run.builderCheck.isOpen { run.builderCheck = AgentRunSession.BuilderCheck() }
            // Sent, but no run started before the quit: nothing ran, so the send goes again.
            if unbound {
                run.phase = .dispatch
                run.docSent = false
                run.sendPending = true
            }
        }) else { return }
        Self.trace("agent run restored board=\(boardID.uuidString.prefix(8)) id=\(island)"
                   + " phase=\(run.phase.rawValue) plan_ready=\(run.planReady) send_pending=\(run.sendPending)"
                   + " work=\(run.workRunID.map { String($0.uuidString.prefix(8)) } ?? "none")"
                   + (unbound ? " resent=unbound" : ""))
        guard run.isPreparing else {
            agentRunBoardFeed.resumed(board: boardID)
            return
        }
        if !run.planReady, let pack = agentRunPack {
            startAgentRunPlan(run, pack: pack, boardID: boardID)
        }
        if !run.graphSearched { startAgentRunGraphSearch(run, boardID: boardID) }
        if run.planReady, run.sendPending { sendPendingLoopBrief(boardID: boardID) }
        startAgentRunBuilderCheckIfDue(boardID: boardID)
    }

    /// Never a model name.
    func agentRunAgentName(boardID: UUID) -> String {
        guard let board = manager.boards.first(where: { $0.id == boardID }) else {
            return HarnessRegistry.current.defaultID.displayName
        }
        let session = manager.typedTurnSession(for: board)
        return (manager.lookupVerb(forSessionID: session.sessionID) ?? HarnessRegistry.current.defaultID).displayName
    }

    /// The search runs beside the plan call and never holds it. Below ~3 s a `--head` search on a large repo always fails.
    static let agentRunGraphSearchCap: TimeInterval = 6

    /// Hits are kept only when the file is in the board's folder.
    func startAgentRunGraphSearch(_ session: AgentRunSession, boardID: UUID) {
        guard let folder = manager.boards.first(where: { $0.id == boardID })?.cwd else { return }
        let query = session.request
        let id = session.id
        Task { [weak self] in
            let started = Date()
            let graph = EntireCodeGraph(options: .init(idleTimeout: Self.agentRunGraphSearchCap, readerGrace: 2))
            let (result, root) = await Task.detached { () -> (Result<[ResolvedSymbol], GraphUnavailable>, String?) in
                (await graph.search(query: query, cwd: folder, topK: 8),
                 AppModel.git(["rev-parse", "--show-toplevel"], in: folder, cap: 4_096)?
                    .trimmingCharacters(in: .whitespacesAndNewlines))
            }.value
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            var found: [AgentRunSession.Part] = []
            var outcome = "ok"
            var dropped = 0
            switch result {
            case let .success(hits):
                // The graph names files from the repository root, which is not always the board's folder.
                let bases = [root, folder].compactMap { $0 }.filter { !$0.isEmpty }
                func exists(_ file: String) -> Bool {
                    if file.hasPrefix("/") { return FileManager.default.fileExists(atPath: file) }
                    return bases.contains { FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent(file)) }
                }
                var seen = Set<String>()
                for hit in hits where seen.insert(hit.file).inserted {
                    guard exists(hit.file) else { dropped += 1; continue }
                    found.append(AgentRunSession.Part(path: hit.file, symbol: hit.symbol,
                                                      why: "Found by the code graph for the request"))
                    if found.count == 5 { break }
                }
            case let .failure(reason):
                outcome = "\(reason)"
            }
            let planLanded = AgentRunStore.shared.session(board: boardID).map { $0.id == id && $0.planReady } ?? false
            Self.trace("agent run graph search board=\(boardID.uuidString.prefix(8)) ms=\(ms) outcome=\(outcome)"
                       + " parts=\(found.count) dropped=\(dropped) root=\(root ?? "none")"
                       + " cap=\(Int(Self.agentRunGraphSearchCap))s blocks_plan=no plan=\(planLanded ? "landed" : "pending")")
            guard let self else { return }
            let updated = AgentRunStore.shared.update(board: boardID, only: id) { run in
                run.graphParts = found
                run.graphSearched = true
            }
            if updated != nil { self.renderAgentRunIsland(boardID: boardID) }
        }
    }

    /// Typing in a loop card's answer box is never a turn; Go takes the draft.
    /// The island is not rewritten here, so the box keeps focus. Returns `true` when the action was a draft.
    func loopDraft(boardID: UUID, islandID: String, action: IslandAction) -> Bool {
        guard action.actionType == LoopCard.draftActionType else { return false }
        guard let draft = LoopCard.draft(paramsJSON: action.paramsJSON) else { return true }
        let pack: String
        let selfFill: (before: Bool, after: Bool)
        if let session = BrainstormStore.shared.session(board: boardID), session.isPreparing,
           session.islandID == islandID {
            pack = "Brainstorm"
            let updated = BrainstormStore.shared.update(board: boardID, only: session.id) { session in
                session.keepDraft(draft.question, text: draft.text)
                session.lastActivity = Date()
            }
            selfFill = (session.selfFill, updated?.selfFill == true)
        } else if let run = AgentRunStore.shared.session(board: boardID), run.isPreparing {
            pack = "Agent run"
            let updated = AgentRunStore.shared.update(board: boardID, only: run.id) { run in
                run.keepDraft(draft.question, text: draft.text)
                run.lastActivity = Date()
            }
            selfFill = (run.selfFill, updated?.selfFill == true)
        } else {
            return true
        }
        let turnedOn = !selfFill.before && selfFill.after
        let midWalk = turnedOn && isTalking(boardID: boardID)
        let cut = midWalk && voice.isReplying
        Self.trace("loop draft pack=\(pack.lowercased()) board=\(boardID.uuidString.prefix(8)) question=\(draft.question)"
                   + " chars=\(draft.text.count) self_fill=\(selfFill.after) turned_on=\(turnedOn)"
                   + " mid_walk=\(midWalk) cut_reply=\(cut)")
        guard midWalk else { return true }
        if cut { voice.cutReply() }
        voice.announceMilestone(boardID: boardID, context: pack + ": "
            + LoopVoice.selfFillStart("The person started typing an answer on the card"))
        return true
    }

    /// The card's island id, whether or not it is drawn yet.
    static func agentRunIslandID(_ run: AgentRunSession) -> SurfaceID {
        run.islandID ?? ("agentrun-" + run.id.uuidString.lowercased().prefix(8))
    }

    static func advanceAgentRun(_ run: inout AgentRunSession) {
        run.advance()
    }

    // MARK: The island

    func renderAgentRunIsland(boardID: UUID, journal: Bool = true) {
        guard let run = AgentRunStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        // The card fills the window while the voice walks it.
        defer {
            renderAgentRunDoc(boardID: boardID)
            presentAgentRunIfWalking(boardID: boardID)
        }
        let work = AgentRunStore.shared.work(of: run)
        let labels = agentRunPack?.presentation.sectionLabels ?? [:]
        let text = AgentRunIsland.text(run, work: work, labels: labels, voiceWalk: isTalking(boardID: boardID))
        let title = AgentRunIsland.title(run)
        if let island = run.islandID, coordinator.document[island]?.island != nil {
            coordinator.updateDocument(islandID: island, journal: journal, title: title) {
                $0.text = text
                $0.status = .complete
            }
            let sections = AgentRunIsland.sections(run, work: work)
            Self.trace("agent run island written id=\(island) view=\(AgentRunIsland.view(run, work: work)) journal=\(journal)"
                       + " sections=\(sections.joined(separator: ","))")
            voice.loopCardChanged(boardID: boardID, card: island)
            // The view moves to what the run found, once, whenever the card is first drawn done.
            if sections.contains("found"), !run.foundShown {
                AgentRunStore.shared.update(board: boardID, only: run.id) { $0.foundShown = true }
                let moved = coordinator.showRequested(Address(surface: island, part: AgentRunIsland.foundPart), reason: "agent_run_found")
                Self.trace("agent run found shown id=\(island) moved=\(moved)")
            }
            return
        }
        let island = Self.agentRunIslandID(run)
        let document = IslandDocument(text: text, status: .complete,
                                      source: .authored(jobID: run.id, model: "agent-run"))
        let parent = coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent
        coordinator.mintIsland(id: island, type: "openui", title: title, document: document, parentIslandID: parent,
                               cause: "agent_run")
        AgentRunStore.shared.update(board: boardID, only: run.id) { $0.islandID = island }
        showNewSkillCard(island, boardID: boardID, on: coordinator)
        Self.trace("agent run island minted id=\(island) board=\(boardID.uuidString.prefix(8))")
    }

    /// The card is presented while the voice walks its questions. Once per run; Esc stands.
    func presentAgentRunIfWalking(boardID: UUID) {
        guard isTalking(boardID: boardID), let run = AgentRunStore.shared.session(board: boardID), run.isLive,
              !run.presentedForWalk, let island = run.islandID,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let doc = run.docID.flatMap { coordinator.document[$0]?.kind == .island ? $0 : nil }
        let shown = doc.map { coordinator.presentSplit(main: island, companion: $0) } ?? coordinator.presentIsland(island)
        guard shown else { return }
        AgentRunStore.shared.update(board: boardID, only: run.id) { $0.presentedForWalk = true }
        Self.trace("agent run presented island=\(island) doc=\(doc ?? "none") layout=\(doc == nil ? "single" : "split")")
    }

    // MARK: The brief doc

    /// The board half of the run's brief; a brainstorm hand-off's design doc is a view in play, as it now reads.
    func agentRunBoard(_ run: AgentRunSession, boardID: UUID) -> TaskBrief.Board {
        guard let design = run.design else { return cardBoard(run, boardID: boardID) }
        let brainstorm = BrainstormStore.shared.session(board: boardID)
        let live = brainstorm?.docID.flatMap { canvasRegistry.coordinator(for: boardID)?.editableMarkdown($0) }
        let doc = (design.fromApproved ? "Design doc the person approved" : "Design doc so far, not approved")
            + (design.designPath.map { ", saved at \($0)" } ?? "") + ":\n"
            + BrainstormHandoff.withoutForks(live ?? design.markdown)
        // The design doc carries the brainstorm's answers.
        var board = cardBoard(run, boardID: boardID, views: [doc])
        if let brainstorm { board.leaveOutFormInput(brainstorm) }
        return board
    }

    /// No model call. Kept current whether or not the doc is open, so a send always has the brief it shows.
    func renderAgentRunDoc(boardID: UUID, open: Bool = false) {
        guard let run = AgentRunStore.shared.session(board: boardID), run.isPreparing, !run.docSent,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let live = Self.liveLoopDoc(run.docID, in: coordinator)
        let folder = manager.hasNoProject(boardID: boardID) ? nil : manager.boards.first { $0.id == boardID }?.cwd
        let merged = AgentRunDoc.merged(run, board: agentRunBoard(run, boardID: boardID), folder: folder,
                                        current: live.markdown)
        // The person removed the doc, or never opened it: the brief is kept, the doc is not minted.
        guard live.id != nil || (open && run.docID == nil) else {
            AgentRunStore.shared.update(board: boardID, only: run.id) {
                $0.wroteDoc($0.docID, markdown: merged.markdown, written: merged.written, person: merged.person)
            }
            return
        }
        let out = Self.writeLoopDoc(merged, id: live.id, in: coordinator, kind: .agentRunBrief,
                                    title: AgentRunDoc.title(run), parent: run.islandID, cause: "agent_run",
                                    by: "agent-run")
        AgentRunStore.shared.update(board: boardID, only: run.id) {
            $0.wroteDoc(out.id, markdown: coordinator.editableMarkdown(out.id) ?? merged.markdown,
                        written: out.written, person: merged.person)
        }
        guard out.changed else { return }
        coordinator.refreshDocumentHeader(out.id)
        Self.trace("agent run brief doc id=\(out.id) board=\(boardID.uuidString.prefix(8))"
                   + " outcome=\(out.minted ? "opened" : "updated") kept_person=\(merged.person.count)"
                   + " version=\(coordinator.editableDocument(out.id)?.version ?? 0) phase=\(run.phase.rawValue)")
    }

    func openAgentRunDoc(boardID: UUID) {
        renderAgentRunDoc(boardID: boardID, open: true)
        guard let run = AgentRunStore.shared.session(board: boardID), let island = run.islandID,
              let doc = run.docID, let coordinator = canvasRegistry.coordinator(for: boardID),
              coordinator.canvas.presentedIslandID == island, coordinator.canvas.presentedCompanionID != doc else { return }
        let shown = coordinator.presentSplit(main: island, companion: doc)
        Self.trace("agent run presented island=\(island) doc=\(doc) layout=split shown=\(shown) reason=brief doc opened")
    }

    /// The doc stays as sent: it is what the agent received.
    func sealAgentRunDoc(boardID: UUID) {
        guard let run = AgentRunStore.shared.session(board: boardID), !run.isPreparing, !run.docSent,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        AgentRunStore.shared.update(board: boardID, only: run.id) { $0.docSent = true }
        guard let docID = Self.liveLoopDoc(run.docID, in: coordinator).id,
              let doc = coordinator.editableDocument(docID) else { return }
        // The run's own id stands for the task until the work binds (`bindAgentRunDoc`).
        coordinator.setSent(docID, SentRecord(version: doc.version, markdown: doc.markdown, taskID: run.workTaskID ?? run.id))
        Self.trace("agent run brief doc id=\(docID) board=\(boardID.uuidString.prefix(8)) outcome=sent version=\(doc.version)")
    }

    func bindAgentRunDoc(boardID: UUID, taskID: UUID, runID: UUID) {
        guard let run = AgentRunStore.shared.session(board: boardID), run.docSent, let docID = run.docID,
              let coordinator = canvasRegistry.coordinator(for: boardID),
              let sent = coordinator.editableDocument(docID)?.sent, sent.runID != runID else { return }
        coordinator.setSent(docID, SentRecord(version: sent.version, markdown: sent.markdown, taskID: taskID, runID: runID))
        Self.trace("agent run brief doc id=\(docID) board=\(boardID.uuidString.prefix(8)) outcome=bound"
                   + " task=\(taskID.uuidString.prefix(8))")
    }

    // MARK: The plan call

    static let agentRunMaterialCap = 12_000

    func startAgentRunPlan(_ session: AgentRunSession, pack: PresentationSkill, boardID: UUID) {
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        var opening = ["Request: " + session.request] + (folder.map { ["Project folder: " + $0] } ?? [])
        if let design = session.design {
            opening.append("Design doc" + (design.fromApproved ? " (approved)" : " (not approved)") + ":\n"
                           + BrainstormHandoff.withoutForks(design.markdown))
            if !design.openQuestions.isEmpty {
                opening.append("Still open in the doc:\n" + design.openQuestions.map { "- " + $0 }.joined(separator: "\n"))
            }
        }
        let sources = pack.presentation.quickSources
        // The knowledge base notes are read from disk off the main actor.
        let gitText = sources.contains("git") ? quickSourceText("git", boardID: boardID) : nil
        let readsKB = sources.contains("kb")
        let role = session.design != nil && pack.presentation.prompt("quick_fill_design") != nil ? "quick_fill_design" : "quick_fill"
        let instructions = (pack.presentation.prompt(role) ?? "") + "\n" + pack.planSchemaJSON
        let retryLine = pack.presentation.prompt("quick_fill_not_json")
        let started = Date()
        let id = session.id
        Task { [weak self] in
            var material = opening
            for source in sources where source == "kb" || source == "git" {
                var text = gitText
                if source == "kb" {
                    text = readsKB ? await Task.detached {
                        AppModel.knowledgeBaseNotes(boardID: boardID, folder: folder)
                    }.value : nil
                }
                if let text, !text.isEmpty { material.append(text) }
            }
            let message = String(material.joined(separator: "\n\n").prefix(Self.agentRunMaterialCap))
            let log = LoopCallLog.file(boardID: boardID, role: "agent-run-" + role, at: started)
            await LoopCallLog.write(log, title: "Agent run plan", boardID: boardID, role: role, started: started,
                                    instructions: instructions, material: message, attempts: [], outcome: nil)
            Self.trace("agent run plan started board=\(boardID.uuidString.prefix(8)) chars=\(message.count)"
                       + " call_log=\(log.path)")
            var plan: [String: Any]?
            var failure = "no route"
            var attempts: [LoopCallLog.Attempt] = []
            if let call = await LivePastePlanCall.make(repoPath: folder) {
                for attempt in 0..<2 {
                    let sent = attempt == 0 ? message : [message, retryLine].compactMap { $0 }.joined(separator: "\n\n")
                    do {
                        let reply = try await call(instructions, sent)
                        attempts.append(.init(sent: sent, reply: reply))
                        if let parsed = Self.jsonObject(in: reply), !(parsed["questions"] == nil && parsed["goal"] == nil) {
                            plan = parsed
                            break
                        }
                        failure = "not json"
                    } catch {
                        attempts.append(.init(sent: sent, error: "\(error)"))
                        failure = "call(\(error))"
                    }
                }
            }
            await LoopCallLog.write(log, title: "Agent run plan", boardID: boardID, role: role, started: started,
                                    instructions: instructions, material: message, attempts: attempts,
                                    outcome: plan != nil ? "ok" : failure)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let self else { return }
            let asksFolder = plan != nil && self.manager.hasNoProject(boardID: boardID)
            let updated = AgentRunStore.shared.update(board: boardID, only: id) { run in
                if let plan {
                    run.apply(plan: plan)
                    if asksFolder { run.askProjectFolderFirst() }
                } else {
                    // One open question keeps a slot for the person's reply.
                    run.planFailed = true
                    run.questions = [AgentRunSession.Question(
                        id: AgentRunSession.fallbackQuestionID, ask: "What matters most here?",
                        recommended: "Do what the request says, and nothing more.")]
                }
                run.planReady = true
                if run.phase == .understand { run.phase = .sharpen }
                Self.advanceAgentRun(&run)
            }
            Self.trace("agent run plan board=\(boardID.uuidString.prefix(8)) ok=\(plan != nil) ms=\(ms)"
                       + (plan == nil ? " reason=\(failure)" : "")
                       + " questions=\(updated?.questions.count ?? 0) asked=\(updated?.askable.count ?? 0)"
                       + " size=\(updated?.size ?? "-") risky=\(updated?.risky ?? false)"
                       + " assumptions=\(updated?.assumptions.count ?? 0) slices=\(updated?.sliced == true ? updated?.steps.count ?? 0 : 0)"
                       + " done_when=\(updated?.doneWhen.count ?? 0) failure_modes=\(updated?.failureModes.count ?? 0)"
                       + " asks_folder=\(asksFolder)"
                       + " graph_search=\(updated?.graphSearched == true ? "done" : "pending") graph_waited=no"
                       + " call_log=\(log.path)")
            guard let updated else { return }
            self.renderAgentRunIsland(boardID: boardID)
            if updated.sendPending {
                self.sendPendingLoopBrief(boardID: boardID)
                return
            }
            if !updated.planFailed, !updated.openQuestions.isEmpty {
                self.openAgentRunDoc(boardID: boardID)
            }
            let now = AgentRunStore.shared.session(board: boardID).flatMap { $0.id == id ? $0 : nil } ?? updated
            let ready = Self.agentRunReadyMilestone(now)
            self.voice.announceMilestone(boardID: boardID, context: ready.context, afterReply: true, offer: ready.offer,
                                         check: Self.agentRunLineCheck(boardID: boardID, run: now, heldAt: Date()))
            self.askNewAppIfEmpty(boardID: boardID)
            self.startAgentRunBuilderCheckIfDue(boardID: boardID)
        }
    }

    static func agentRunReadyMilestone(_ run: AgentRunSession) -> VoiceModel.MilestoneLine {
        let line = agentRunReadyLine(run)
        guard run.planReady, !run.planFailed, run.openQuestions.isEmpty, !run.waiting, !run.sendPending else {
            return .init(context: line, offer: nil)
        }
        return .init(context: line, offer: Decide.Offer(asked: "Send the brief to a background agent now?",
                                                        kind: .sendLoopBrief(pack: "agent-run",
                                                                             request: run.goal.isEmpty ? run.request : run.goal)))
    }

    nonisolated static func agentRunLineState(_ run: AgentRunSession?) -> String {
        guard let run else { return "gone" }
        return "run=\(run.id.uuidString.prefix(8).lowercased()) phase=\(run.phase.rawValue) asked=\(run.askedID ?? "none")"
            + " open=\(run.openQuestions.isEmpty ? "none" : run.openQuestions.map(\.id).joined(separator: ","))"
            + " self_fill=\(run.selfFill) waiting=\(run.waiting)"
    }

    /// No line once the person acted on the run after `heldAt`: that turn's own reply says what comes next.
    static func agentRunLineCheck(boardID: UUID, run: AgentRunSession, heldAt: Date) -> VoiceModel.MilestoneCheck {
        let id = run.id
        return .init(planned: agentRunLineState(run)) {
            let now = AgentRunStore.shared.session(board: boardID).flatMap { $0.id == id ? $0 : nil }
            let state = agentRunLineState(now)
            guard let now, now.isLive, now.isPreparing, now.lastActivity <= heldAt else { return (state, nil) }
            return (state, agentRunReadyMilestone(now))
        }
    }

    static func agentRunReadyLine(_ run: AgentRunSession) -> String {
        if run.planFailed {
            return "Agent run: the questions could not be prepared. Say so in one short line, and ask the person"
                + " what matters most about the work. Nothing is sent."
        }
        if let next = run.nextQuestion {
            // The ways to go on come first.
            return "Agent run: the questions are ready. "
                + LoopVoice.agentRunOpening(questions: run.openQuestions.count, briefBeside: run.docID != nil)
                + " " + LoopVoice.ask(next)
        }
        return "Agent run: the plan is ready and no open question changes the build. "
            + LoopVoice.askToSend
    }

    nonisolated static func jsonObject(in text: String) -> [String: Any]? {
        guard let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(String(text[open...close]).utf8))) as? [String: Any]
    }
}
