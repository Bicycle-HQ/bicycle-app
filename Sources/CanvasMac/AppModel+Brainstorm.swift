import Base
import Compose
import Decide
import JournalKit
import KnowledgeBase
import Runtime
import Stage
import Work
import Foundation

// Brainstorm steps use tool-free quick-fill calls so the voice never waits for an agent; every step is idempotent.

extension AppModel {

    var brainstormPack: PresentationSkill? {
        PresentationSkillRegistry.shared.skill(forSubject: PresentationSkill.brainstormSubject)
    }

    func applyBrainstormStep(_ step: Decide.BrainstormStep, boardID: UUID, turn: UUID? = nil) {
        let store = BrainstormStore.shared
        let prior = store.session(board: boardID)
        var sent: Bool?
        Self.trace("brainstorm step board=\(boardID.uuidString.prefix(8)) step=\(step.traceName)")
        switch step {
        case .offTopic: break
        case .otherWork, .replace:
            store.update(board: boardID) { session in
                session.otherTurns = 0
                session.lastActivity = Date()
            }
        default:
            store.update(board: boardID) { session in
                session.otherTurns = 0
                session.lastActivity = Date()
                session.pendingRequest = nil
            }
        }
        switch step {
        case let .open(request, by, buildsProject):
            openBrainstorm(request: request, by: by, buildsProject: buildsProject, boardID: boardID)
        case let .replace(request):
            dropBrainstorm(boardID: boardID, reason: "replaced by new work")
            openAgentRun(request: request, boardID: boardID)
        case .cancel:
            dropBrainstorm(boardID: boardID, reason: "cancel")
        case .offTopic:
            let session = store.update(board: boardID) { session in
                guard session.isLive else { return }
                session.otherTurns += 1
                if session.otherTurns >= BrainstormSession.otherTurnLimit { session.paused = true }
            }
            if session?.paused == true {
                Self.trace("brainstorm parked board=\(boardID.uuidString.prefix(8)) reason=turns about something else")
                renderBrainstorm(boardID: boardID)
            }
        case let .approve(by, build):
            approveBrainstorm(boardID: boardID, by: by)
            if build { sent = handOffBrainstorm(boardID: boardID, fromApproved: true) }
        case let .send(by):
            // Send works in any phase: open questions take Bicycle's picks; with no doc, the state so far is handed off.
            let before = store.session(board: boardID)
            let after = store.update(board: boardID) { $0.take(step) }
            renderBrainstorm(boardID: boardID)
            if after?.docID != nil { approveBrainstorm(boardID: boardID, by: by) }
            let approved = store.session(board: boardID)?.phase == .approved
            Self.trace("brainstorm send board=\(boardID.uuidString.prefix(8)) by=\(by)"
                       + " phase=\(before?.phase.rawValue ?? "-") picks=\(before?.openForSend.count ?? 0) approved=\(approved)")
            sent = handOffBrainstorm(boardID: boardID, fromApproved: approved)
        case .sendPending:
            let session = store.update(board: boardID) { $0.take(step) }
            Self.trace("brainstorm send pending board=\(boardID.uuidString.prefix(8))"
                       + " reason=\(session?.planReady == false ? "plan-not-ready" : "asks-first")")
            renderBrainstorm(boardID: boardID)
            if let session, session.planReady, session.needsProjectFolder { chooseLoopProjectFolder(boardID: boardID) }
        default:
            let before = store.session(board: boardID)
            let after = store.update(board: boardID) { $0.take(step) }
            guard let before, let after else { return }
            if after.phase != before.phase {
                Self.trace("brainstorm phase board=\(boardID.uuidString.prefix(8)) \(before.phase.rawValue)->\(after.phase.rawValue)")
            }
            if after.askedID != before.askedID || after.selfFill != before.selfFill {
                Self.trace("brainstorm loop board=\(boardID.uuidString.prefix(8)) step=\(step.traceName)"
                           + " next=\(after.askedID ?? "none") self_fill=\(after.selfFill)")
            }
            renderBrainstorm(boardID: boardID)
            afterBrainstormChange(boardID: boardID, before: before, after: after)
            if after.pickedProjectFolder(since: before) { chooseLoopProjectFolder(boardID: boardID) }
            sendOnceStartIsSettled(before: before, after: after, boardID: boardID)
            askNewAppIfEmpty(boardID: boardID)
            startBrainstormBuilderCheckIfDue(boardID: boardID)
        }
        if let turn {
            TurnRecords.append(op: turn, Self.brainstormOutcome(step, before: prior, after: store.session(board: boardID),
                                                                sent: sent))
        }
    }

    /// What the step did, on its turn's record; the voice says only this about the card.
    nonisolated static func brainstormOutcome(_ step: Decide.BrainstormStep, before: BrainstormSession?,
                                              after: BrainstormSession?, sent: Bool?) -> TurnRecord.Outcome {
        func outcome(_ state: String, _ reason: String?) -> TurnRecord.Outcome {
            TurnRecord.Outcome(part: "brainstorm", state: state, reason: reason)
        }
        switch (step, sent) {
        case (_, true?):
            return outcome("sent", "handed to a new agent run with the design doc as its brief; the agent starts once"
                           + " its plan is written, with no more questions" + picksLine(before?.openForSend ?? []))
        case (_, false?):
            return outcome("not-sent", "the design doc is not approved")
        case (.sendPending, _):
            return outcome("send-waits", after?.planReady == false ? "it goes once the plan is written"
                           : "it goes once a project folder is picked")
        case (.approve, _):
            return outcome("approved", "the design doc is approved and saved in the project")
        case (.cancel, _), (.replace, _):
            return outcome("dropped", "nothing was built")
        default:
            return outcome(step.traceName, loopState(after))
        }
    }

    /// "; Bicycle's picks for the 2 question(s) left open: …", or nothing when none was open.
    nonisolated static func picksLine(_ picks: [LoopQuestion]) -> String {
        picks.isEmpty ? "" : "; Bicycle's picks for the \(picks.count) question(s) left open: "
            + picks.map { "\($0.ask) \($0.recommended)" }.joined(separator: "; ")
    }

    /// How many questions are open and which comes next; nil once the loop is gone.
    nonisolated static func loopState<P: LoopPack>(_ loop: P?) -> String? {
        guard let loop else { return nil }
        return "\(loop.openQuestions.count) question(s) open on the card"
            + (loop.nextQuestion.map { "; next: \($0.ask)" } ?? "")
    }

    /// Once per brainstorm, in the draft phase, unless the loop waits on the person or the empty-folder question is open.
    func startBrainstormBuilderCheckIfDue(boardID: UUID) {
        guard let session = BrainstormStore.shared.session(board: boardID), session.isLive,
              session.phase == .draft, session.builderCheck.status == .none, !session.waiting,
              session.question(QuestionLoop.newAppID)?.isOpen != true, let pack = brainstormPack else { return }
        startBuilderCheck(boardID: boardID, pack: pack)
    }

    func afterBrainstormChange(boardID: UUID, before: BrainstormSession, after: BrainstormSession) {
        guard let pack = brainstormPack else { return }
        switch after.phase {
        case .frontier, .playback:
            guard after.phase != before.phase || after.questions != before.questions || after.stated != before.stated
            else { break }
            // A change that only closes questions starts no refill while a question is left; a refill after each answer is too slow.
            if after.phase == before.phase, after.stated == before.stated,
               Self.onlyClosesQuestions(before: before.questions, after: after.questions),
               after.nextQuestion != nil {
                Self.trace("brainstorm refill skipped reason=open-questions open=\(after.openQuestions.count)"
                           + " board=\(boardID.uuidString.prefix(8)) next=\(after.nextQuestion?.id ?? "none")")
                break
            }
            if after.phase == .frontier, before.phase == .frontier, before.nextQuestion != nil,
               after.nextQuestion == nil, !after.capReached {
                BrainstormStore.shared.update(board: boardID, only: after.id) { $0.sendOfferDue = true }
            }
            startBrainstormFill(boardID: boardID, pack: pack, refill: true)
        case .approaches where after.approaches.isEmpty:
            startBrainstormFill(boardID: boardID, pack: pack, refill: true)
        case .draft where before.phase != .draft:
            askNewAppIfEmpty(boardID: boardID)
            startBrainstormBuilderCheckIfDue(boardID: boardID)
        default:
            break
        }
    }

    nonisolated static func onlyClosesQuestions(before: [LoopQuestion], after: [LoopQuestion]) -> Bool {
        guard before.map(\.id) == after.map(\.id) else { return false }
        for (old, new) in zip(before, after) where old != new {
            guard old.isOpen, !new.isOpen else { return false }
        }
        return true
    }

    func openBrainstorm(request: String, by: BrainstormSession.OpenedBy, buildsProject: Bool = true, boardID: UUID) {
        let store = BrainstormStore.shared
        if AgentRunStore.shared.session(board: boardID)?.isLive == true {
            Self.trace("brainstorm not opened board=\(boardID.uuidString.prefix(8)) reason=agent run live")
            return
        }
        if let held = store.session(board: boardID) {
            if held.isLive {
                guard !held.planReady, held.request != request else { return }
                store.update(board: boardID, only: held.id) { $0.request = request }
                renderBrainstorm(boardID: boardID)
                return
            }
            if held.isPreparing { dropBrainstorm(boardID: boardID, reason: "a new brainstorm opened") }
        }
        guard let pack = brainstormPack else {
            Self.trace("brainstorm not opened board=\(boardID.uuidString.prefix(8)) reason=no brainstorm pack")
            return
        }
        let session = store.open(board: boardID, request: request, by: by, contractJSON: pack.contractJSON)
        let asksFolder = buildsProject && manager.hasNoProject(boardID: boardID)
        // Question counts come from settings (dev mode's while on).
        let limits = Self.loopLimits()
        store.update(board: boardID, only: session.id) { session in
            session.buildsProject = buildsProject
            session.questionCap = limits.cap
            session.enoughAfter = limits.enoughAfter
            if asksFolder { session.askProjectFolderFirst() }
        }
        renderBrainstorm(boardID: boardID)
        let now = store.session(board: boardID)
        Self.trace("brainstorm opened board=\(boardID.uuidString.prefix(8)) island=\(now?.islandID ?? "none")"
                   + " doc=\(now?.docID ?? "none") by=\(by.rawValue) builds_project=\(buildsProject)"
                   + " asks_folder=\(asksFolder) enough_after=\(limits.enoughAfter) cap=\(limits.cap)")
        startBrainstormFill(boardID: boardID, pack: pack, refill: false)
        startBrainstormGraphSearch(session, boardID: boardID)
    }

    /// The board's brainstorm outlives a quit and comes back in its phase. Work the quit
    /// cut off starts again: the fill, the fact runs, the builder check and a pending send.
    func brainstormBoardOpened(boardID: UUID) {
        let store = BrainstormStore.shared
        guard let saved = store.restore(board: boardID) else { return }
        // A card the person deleted is not brought back.
        guard let island = saved.islandID, canvasRegistry.coordinator(for: boardID)?.document[island]?.island != nil else {
            store.close(board: boardID)
            Self.trace("brainstorm not restored board=\(boardID.uuidString.prefix(8)) reason=card gone")
            return
        }
        guard let session = store.update(board: boardID, only: saved.id, { session in
            // Coming back to the board is activity, so the idle limit does not park it at once.
            session.lastActivity = Date()
            session.askedAt = Date()
            session.refillInFlight = false
            if session.builderCheck.isOpen { session.builderCheck = BrainstormSession.BuilderCheck() }
            let open = Set(session.questions.filter(\.isOpen).map(\.id))
            session.factRuns.removeAll { open.contains($0.questionID) }
        }) else { return }
        Self.trace("brainstorm restored board=\(boardID.uuidString.prefix(8)) id=\(island) phase=\(session.phase.rawValue)"
                   + " plan_ready=\(session.planReady) send_pending=\(session.sendPending)"
                   + " refill=\(saved.refillInFlight || saved.refillPending)")
        renderBrainstorm(boardID: boardID)
        guard session.isPreparing, let pack = brainstormPack else { return }
        if !session.planReady {
            startBrainstormFill(boardID: boardID, pack: pack, refill: false)
            startBrainstormGraphSearch(session, boardID: boardID)
        } else if saved.refillInFlight || saved.refillPending {
            startBrainstormFill(boardID: boardID, pack: pack, refill: true)
        } else {
            startFactRuns(boardID: boardID, pack: pack)
        }
        if session.planReady, session.sendPending { sendPendingLoopBrief(boardID: boardID) }
        startBrainstormBuilderCheckIfDue(boardID: boardID)
    }

    nonisolated static func loopLimits() -> (cap: Int, enoughAfter: Int) {
        let t = DevModeStore.shared.effective
        return (Int(t.loopQuestionCap.rounded()), Int(t.loopEnoughAfter.rounded()))
    }

    func dropBrainstorm(boardID: UUID, reason: String) {
        let store = BrainstormStore.shared
        guard let session = store.session(board: boardID) else { return }
        dropBrainstormBuilderCheck(boardID: boardID, reason: "phase-over")
        store.close(board: boardID)
        if let island = session.islandID {
            let title = "Dropped: " + BrainstormIsland.title(session)
            canvasRegistry.coordinator(for: boardID)?.updateDocument(islandID: island, journal: true, title: title) {
                $0.text = BrainstormIsland.droppedText(title: title)
            }
        }
        Self.trace("brainstorm closed board=\(boardID.uuidString.prefix(8)) reason=\(reason) nothing built")
    }

    // MARK: The island and the doc

    func renderBrainstorm(boardID: UUID) {
        renderBrainstormIsland(boardID: boardID)
        renderBrainstormDoc(boardID: boardID)
        presentBrainstormIfWalking(boardID: boardID)
        showBrainstormDocIfPointed(boardID: boardID)
    }

    /// Card and design doc side by side while the voice walks; once per brainstorm, so Esc stands.
    func presentBrainstormIfWalking(boardID: UUID) {
        guard isTalking(boardID: boardID), let session = BrainstormStore.shared.session(board: boardID),
              session.isLive, !session.presentedForWalk, let island = session.islandID,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let doc = session.docID.flatMap { coordinator.document[$0]?.kind == .island ? $0 : nil }
        let shown = doc.map { coordinator.presentSplit(main: island, companion: $0) } ?? coordinator.presentIsland(island)
        guard shown else { return }
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.presentedForWalk = true }
        Self.trace("brainstorm presented island=\(island) doc=\(doc ?? "none") layout=\(doc == nil ? "single" : "split")")
    }

    /// The lit field owns the card's view; otherwise read-along moved the view to the brief's copy of the question.
    func loopHoldsField(boardID: UUID) -> Bool {
        guard isTalking(boardID: boardID) else { return false }
        if let session = BrainstormStore.shared.session(board: boardID), session.isLive,
           LoopCard.litField(session, voiceWalk: true) != nil { return true }
        if let run = AgentRunStore.shared.session(board: boardID), run.isLive,
           LoopCard.litField(run, voiceWalk: true) != nil { return true }
        return false
    }

    /// Pointing at the design doc moves the camera there, once per phase.
    func showBrainstormDocIfPointed(boardID: UUID) {
        guard let session = BrainstormStore.shared.session(board: boardID), session.pointsAtDoc,
              session.docShownIn != session.phase, let docID = session.docID,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let inSplit = coordinator.canvas.presentedCompanionID == docID || coordinator.canvas.presentedIslandID == docID
        let shown = inSplit || coordinator.revealIsland(docID)
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.docShownIn = session.phase }
        Self.trace("brainstorm doc shown id=\(docID) phase=\(session.phase.rawValue) revealed=\(shown)")
    }

    /// A skill card minted by the turn being staged moves the view only when that turn's camera says so.
    func showNewSkillCard(_ island: String, boardID: UUID, on coordinator: BoardCanvasCoordinator) {
        guard TurnRecord.movesView(TurnRecords.latest(boardID: boardID), to: island) else {
            Self.trace("skill card shown in place id=\(island) reason=the turn's camera holds the view")
            return
        }
        _ = coordinator.showRequested(Address(surface: island))
    }

    func renderBrainstormIsland(boardID: UUID) {
        guard let session = BrainstormStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        let labels = brainstormPack?.presentation.sectionLabels ?? [:]
        let text = BrainstormIsland.text(session, labels: labels, voiceWalk: isTalking(boardID: boardID))
        let title = BrainstormIsland.title(session)
        if let island = session.islandID, coordinator.document[island]?.island != nil {
            coordinator.updateDocument(islandID: island, journal: true, title: title) {
                $0.text = text
                $0.status = .complete
            }
            Self.trace("brainstorm island written id=\(island) phase=\(session.phase.rawValue)"
                       + " sections=\(BrainstormIsland.sections(session).joined(separator: ","))")
            voice.loopCardChanged(boardID: boardID, card: island)
            return
        }
        let island = "brainstorm-" + session.id.uuidString.lowercased().prefix(8)
        let document = IslandDocument(text: text, status: .complete,
                                      source: .authored(jobID: session.id, model: "brainstorm"))
        let parent = coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent
        coordinator.mintIsland(id: island, type: "openui", title: title, document: document, parentIslandID: parent,
                               cause: "brainstorm")
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.islandID = island }
        showNewSkillCard(island, boardID: boardID, on: coordinator)
        Self.trace("brainstorm island minted id=\(island) board=\(boardID.uuidString.prefix(8))")
    }

    /// A section the person edited keeps their text; after approval the doc is not written.
    func renderBrainstormDoc(boardID: UUID) {
        guard let session = BrainstormStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        guard session.phase != .approved, session.phase != .handedOff else { return }
        let live = Self.liveLoopDoc(session.docID, in: coordinator)
        let merged = BrainstormDoc.merged(session, current: live.markdown)
        let out = Self.writeLoopDoc(merged, id: live.id, in: coordinator, kind: .design, title: "Design: " + session.topic,
                                    parent: session.islandID, cause: "brainstorm", by: "brainstorm")
        BrainstormStore.shared.update(board: boardID, only: session.id) { session in
            session.docID = out.id
            session.docWritten = out.written
            session.personSections = merged.person
        }
        if out.changed {
            coordinator.refreshDocumentHeader(out.id)
            Self.trace("brainstorm doc written id=\(out.id) version=\(coordinator.editableDocument(out.id)?.version ?? 0)"
                       + " changed=\(out.changed) kept_person=\(merged.person.count)")
        }
    }

    static func liveLoopDoc(_ docID: String?, in coordinator: BoardCanvasCoordinator) -> (id: SurfaceID?, markdown: String?) {
        let id = docID.flatMap { coordinator.editableDocument($0) != nil ? $0 : nil }
        return (id, id.flatMap { coordinator.editableMarkdown($0) })
    }

    /// Returns what Bicycle wrote as the doc stores it, so the next write can tell an edit by the person.
    static func writeLoopDoc(_ merged: (markdown: String, written: [String: String], person: [String: String]),
                             id docID: SurfaceID?, in coordinator: BoardCanvasCoordinator, kind: DocumentKind,
                             title: String, parent: String?, cause: String, by agent: String)
        -> (id: SurfaceID, minted: Bool, changed: Bool, written: [String: String]) {
        let id: SurfaceID
        var changed = false
        if let docID {
            id = docID
            if coordinator.editableMarkdown(docID)?.trimmingCharacters(in: .whitespacesAndNewlines) != merged.markdown {
                let first = coordinator.editableDocument(docID)?.blocks.first?.id ?? EditableBlock.newID()
                _ = coordinator.replaceBlocks(docID, with: EditableBlock.oneNodeEach(
                    EditableBlock.split(merged.markdown, keeping: first)), by: .agent(agent))
                changed = true
            }
        } else {
            let blocks = EditableBlock.split(merged.markdown, keeping: EditableBlock.newID())
            id = coordinator.mintEditable(kind: kind, title: title, blocks: blocks, parentIslandID: parent, cause: cause)
            // The person's answers are turns, never dictation into the doc.
            coordinator.setWritingFocus(nil)
            changed = true
        }
        let stored = BrainstormDoc.parse(coordinator.editableMarkdown(id) ?? merged.markdown)
        var written = merged.written
        for section in stored where merged.person[section.heading] == nil && written[section.heading] != nil {
            written[section.heading] = section.body
        }
        return (id, docID == nil, changed, written)
    }

    // MARK: The quick fill and the refill

    /// Cuts knowledge base notes first, then git.
    static let brainstormMaterialCap = 64_000

    static let brainstormFillReadsImages = false

    /// One at a time per board; a refill asked for meanwhile runs when it lands.
    func startBrainstormFill(boardID: UUID, pack: PresentationSkill, refill: Bool) {
        let store = BrainstormStore.shared
        guard let session = store.session(board: boardID) else { return }
        if session.refillInFlight {
            store.update(board: boardID, only: session.id) { $0.refillPending = true }
            return
        }
        store.update(board: boardID, only: session.id) { $0.refillInFlight = true; $0.refillPending = false }
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        let sources = pack.presentation.quickSources
        let gitText = sources.contains("git") ? quickSourceText("git", boardID: boardID) : nil
        let readsKB = sources.contains("kb")
        let role = refill ? "refill" : "quick_fill"
        let instructions = (pack.presentation.prompt(role) ?? pack.presentation.prompt("quick_fill") ?? "")
            + "\n" + pack.planSchemaJSON
        let retryLine = pack.presentation.prompt("quick_fill_not_json")
        let turns = brainstormTurns(boardID: boardID, since: session.openedAt.addingTimeInterval(-120))
        let doc = refill ? session.docID.flatMap { canvasRegistry.coordinator(for: boardID)?.editableMarkdown($0) } : nil
        let started = Date()
        let id = session.id
        let editID = "refill-" + String(UUID().uuidString.lowercased().prefix(8))
        let editedDoc = refill ? session.docID.flatMap { docID in
            canvasRegistry.coordinator(for: boardID)?.editableDocument(docID) != nil ? docID : nil
        } : nil
        if let editedDoc {
            canvasRegistry.coordinator(for: boardID)?.beginEditing(editedDoc, editID: editID, section: nil,
                                                                   source: "brainstorm-refill")
        }
        Task { [weak self] in
            let notes = readsKB ? await Task.detached(operation: {
                AppModel.knowledgeBaseNotes(boardID: boardID, folder: folder)
            }).value : nil
            let built = BrainstormMaterial.build(session, inputs: .init(
                folder: folder, turns: turns.words, images: turns.images, doc: doc, git: gitText, kbNotes: notes,
                readsImages: Self.brainstormFillReadsImages), refill: refill, cap: Self.brainstormMaterialCap)
            let message = built.message
            let log = LoopCallLog.file(boardID: boardID, role: role, at: started)
            let title = "Brainstorm " + (refill ? "refill" : "fill")
            await LoopCallLog.write(log, title: title, boardID: boardID, role: role, started: started,
                                    instructions: instructions, material: message, attempts: [], outcome: nil)
            Self.trace("brainstorm \(refill ? "refill" : "fill") started board=\(boardID.uuidString.prefix(8)) chars=\(message.count)"
                       + " parts=\(built.sizesLine) cut=\(built.cutLine) cap=\(Self.brainstormMaterialCap)"
                       + " images=\(turns.images.count) images_examined=\(Self.brainstormFillReadsImages)"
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
                        if let parsed = Self.jsonObject(in: reply),
                           parsed["frontier"] != nil || parsed["said_back"] != nil || parsed["approaches"] != nil {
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
            await LoopCallLog.write(log, title: title, boardID: boardID, role: role, started: started,
                                    instructions: instructions, material: message, attempts: attempts,
                                    outcome: plan != nil ? "ok" : failure)
            // A question the request or an earlier answer already decides goes to Left to the builder (`BrainstormDecided`).
            let decidedCut = DevModeStore.shared.effective.brainstormDecided
            let requestCut = DevModeStore.shared.effective.brainstormRequestAnswered
            func drops(_ reading: BrainstormDecided.Reading) -> Bool {
                reading.drops(cut: decidedCut, requestCut: requestCut)
            }
            var decided: [BrainstormDecided.Reading] = []
            if let parsed = plan, let current = store.session(board: boardID), current.id == id {
                let candidates = BrainstormDecided.candidates(plan: parsed, session: current)
                if candidates.isEmpty {
                    Self.trace("[canvas brainstorm-decided] not-asked board=\(boardID.uuidString.prefix(8))"
                               + " fill=\(role) reason=no-new-question new=0")
                } else {
                    let asked = Date()
                    decided = await JevBrainstormDecided.read(candidates, session: current)
                    for reading in decided { Self.trace(reading.line(cut: decidedCut, requestCut: requestCut)) }
                    let dropped = Set(decided.filter(drops).map(\.candidate.index))
                    plan = BrainstormDecided.removing(dropped, from: parsed)
                    Self.trace("[canvas brainstorm-decided] board=\(boardID.uuidString.prefix(8)) fill=\(role)"
                               + " new=\(candidates.count) dropped=\(dropped.count)"
                               + " by_request=\(decided.filter { $0.requestDrops(requestCut: requestCut) }.count)"
                               + " unanswered=\(decided.filter(\.unanswered).count)"
                               + " decided_by_asked=\(BrainstormDecided.applies(current))"
                               + " cut=\(decidedCut) request_cut=\(requestCut) ms=\(Int(Date().timeIntervalSince(asked) * 1000))")
                }
            }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let self else { return }
            var merge = (added: 0, droppedSettled: 0)
            let before = store.session(board: boardID)
            let updated = store.update(board: boardID, only: id) { session in
                session.refillInFlight = false
                if let plan {
                    merge = session.apply(plan: plan)
                    for reading in decided where drops(reading) { session.leave(reading.leftItem(requestCut: requestCut)) }
                } else if !session.planReady {
                    session.planFailed = true
                    if session.whyAsked.isEmpty { session.whyAsked = "What should be different once this exists?" }
                    session.questions.append(BrainstormSession.Question(
                        id: BrainstormSession.fallbackQuestionID, ask: "What matters most here?",
                        recommended: "Keep it small, and do only what the request says."))
                }
                session.planReady = true
                session.advance()
            }
            Self.trace("brainstorm \(refill ? "refill" : "fill") board=\(boardID.uuidString.prefix(8)) ok=\(plan != nil) ms=\(ms)"
                       + (plan == nil ? " reason=\(failure)" : "")
                       + " frontier=\(updated?.questions.count ?? 0) approaches=\(updated?.approaches.count ?? 0)"
                       + " predicts_next_three=\(updated?.predictsNextThree ?? false)"
                       + (refill ? " added=\(merge.added) dropped_settled=\(merge.droppedSettled)" : "")
                       + " dropped_decided=\(decided.filter(drops).count)"
                       + " left_to_builder=\(updated?.leftToBuilder.count ?? 0) call_log=\(log.path)")
            if let editedDoc {
                self.canvasRegistry.coordinator(for: boardID)?.endEditing(editedDoc, editID: editID,
                                                                          failed: plan == nil || updated == nil)
            }
            guard let updated else { return }
            self.renderBrainstorm(boardID: boardID)
            // The line is dropped if a press or turn changed the card before it is said.
            let check = refill ? nil : self.brainstormLineCheck(boardID: boardID, session: updated, heldAt: Date())
            if !refill, !updated.planFailed, let line = self.brainstormOpeningLine(boardID: boardID) {
                self.voice.announceMilestone(boardID: boardID, context: line, afterReply: true, check: check)
            } else if let line = Self.brainstormReadyLine(before: before, after: updated, refill: refill) {
                if refill, case .sendLoopBrief? = TurnRecords.waiting(boardID: boardID)?.waitsOn.offer?.kind {
                    Self.trace("brainstorm refill line not said board=\(boardID.uuidString.prefix(8))"
                               + " reason=send offer held next=\(updated.nextQuestion?.id ?? "none")")
                } else {
                    self.voice.announceMilestone(boardID: boardID, context: line, check: check)
                }
            }
            self.startFactRuns(boardID: boardID, pack: pack)
            if updated.refillPending {
                self.startBrainstormFill(boardID: boardID, pack: pack, refill: true)
            } else if updated.sendOfferDue {
                self.offerSendAfterRefill(boardID: boardID, session: updated, added: merge.added)
            }
            if !updated.refillPending, updated.phase == .frontier, updated.nextQuestion == nil {
                // With questions done the brainstorm stays at the frontier and waits for a send.
                store.update(board: boardID, only: id) { $0.advance() }
                self.renderBrainstorm(boardID: boardID)
            }
        }
    }

    /// With no question added, the send offer is raised now; an added question is asked by the refill's own line.
    func offerSendAfterRefill(boardID: UUID, session: BrainstormSession, added: Int) {
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.sendOfferDue = false }
        let base = "[canvas loop-enough] pack=brainstorm answered=\(session.answeredCount) n=\(session.enoughAfter)"
            + " cap=\(session.questionCap) levels=unanswered p_enough=unanswered cut=\(Decide.Thresholds.shipped.loopEnoughCut)"
        guard session.isLive, session.phase == .frontier, session.nextQuestion == nil, !session.waiting,
              !session.sendPending else {
            Self.trace(base + " outcome=ask-more reason=refill-added added=\(added)"
                       + " next=\(session.nextQuestion?.id ?? "none") phase=\(session.phase.rawValue)")
            return
        }
        Self.trace(base + " outcome=offer-send reason=no-question-left-after-refill added=\(added)")
        Self.trace("[canvas island-plan] loop last-answer pack=brainstorm stop=no-question-left"
                   + " offer=send_loop_brief:brainstorm held=after-refill outcome=asked-to-send")
        let offer = Decide.Offer(asked: "Send the brief to a background agent now?",
                                 kind: .sendLoopBrief(pack: "brainstorm",
                                                      request: session.saidBack.isEmpty ? session.request : session.saidBack))
        voice.announceMilestone(boardID: boardID, context: "Brainstorm: every question is answered now. Say so in a few"
                                + " words, then " + LoopVoice.askToSend, offer: offer)
    }

    /// `nil` when the voice is already asking or there is no question to open with.
    func brainstormOpeningLine(boardID: UUID) -> String? {
        guard let session = BrainstormStore.shared.session(board: boardID), !session.openQuestions.isEmpty,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return nil }
        let beside = session.docID != nil && coordinator.canvas.presentedCompanionID == session.docID
        Self.trace("brainstorm opening questions=\(session.openQuestions.count) brief_beside=\(beside)")
        return "Brainstorm: you looked at what is there. "
            + LoopVoice.opening(questions: session.openQuestions.count, briefBeside: beside) + " " + session.nextTask
    }

    nonisolated static func brainstormLineState(_ session: BrainstormSession?) -> String {
        guard let session else { return "gone" }
        return "brainstorm=\(session.id.uuidString.prefix(8).lowercased()) phase=\(session.phase.rawValue)"
            + " asked=\(session.askedID ?? "none")"
            + " open=\(session.openQuestions.isEmpty ? "none" : session.openQuestions.map(\.id).joined(separator: ","))"
            + " self_fill=\(session.selfFill) waiting=\(session.waiting)"
    }

    func brainstormLineCheck(boardID: UUID, session: BrainstormSession, heldAt: Date) -> VoiceModel.MilestoneCheck {
        let id = session.id
        return .init(planned: Self.brainstormLineState(session)) { [weak self] in
            let now = BrainstormStore.shared.session(board: boardID).flatMap { $0.id == id ? $0 : nil }
            let state = Self.brainstormLineState(now)
            guard let self, let now, now.isLive, now.isPreparing, now.lastActivity <= heldAt else { return (state, nil) }
            let line = self.brainstormOpeningLine(boardID: boardID)
                ?? Self.brainstormReadyLine(before: nil, after: now, refill: false)
            return (state, line.map { VoiceModel.MilestoneLine(context: $0, offer: nil) })
        }
    }

    static func brainstormReadyLine(before: BrainstormSession?, after: BrainstormSession, refill: Bool) -> String? {
        if !refill {
            if after.planFailed {
                return "Brainstorm: the questions could not be prepared. Say so in one short line, then "
                    + after.nextTask
            }
            return "Brainstorm: you looked at what is there. " + after.nextTask
        }
        let hadApproaches = !(before?.approaches.isEmpty ?? true)
        if after.phase == .approaches, !hadApproaches, !after.approaches.isEmpty {
            return "Brainstorm: the approaches are ready. " + after.nextTask
        }
        if after.phase == .frontier, before?.nextQuestion == nil, let next = after.nextQuestion {
            return "Brainstorm: " + LoopVoice.ask(next)
        }
        return nil
    }

    func brainstormTurns(boardID: UUID, since: Date) -> (words: [BrainstormMaterial.Turn], images: [String]) {
        guard let journal, let board = manager.boards.first(where: { $0.id == boardID }) else { return ([], []) }
        let scope = ConversationScope.board(id: boardID, sessionID: board.sessionID)
        let rows: [(at: Date, text: String)]
        do {
            rows = try journal.userTurns(scope, since: since)
        } catch {
            Self.trace("brainstorm turns not read board=\(boardID.uuidString.prefix(8)) error=\(error)")
            return ([], [])
        }
        var words: [BrainstormMaterial.Turn] = []
        var images: [String] = []
        for row in rows {
            if row.text.hasPrefix(TurnAttachment.pastedImageTurn) {
                guard case let .image(path)? = TurnAttachment.pastedImage(inTurn: row.text) else {
                    images.append("(no file path kept)")
                    continue
                }
                images.append(path)
            } else {
                words.append(.init(at: row.at, text: row.text))
            }
        }
        return (words, images)
    }

    func startBrainstormGraphSearch(_ session: BrainstormSession, boardID: UUID) {
        guard let folder = manager.boards.first(where: { $0.id == boardID })?.cwd else { return }
        let query = session.request
        let id = session.id
        Task { [weak self] in
            let graph = EntireCodeGraph(options: .init(idleTimeout: 6, readerGrace: 2))
            let result = await Task.detached { await graph.search(query: query, cwd: folder, topK: 5) }.value
            guard case let .success(hits) = result, !hits.isEmpty else {
                Self.trace("brainstorm graph search board=\(boardID.uuidString.prefix(8)) hits=0")
                return
            }
            var seen = Set<String>()
            let facts = hits.filter { seen.insert($0.file).inserted }.prefix(5).map {
                BrainstormSession.Fact(fact: "The code graph finds \($0.symbol) in \($0.file).", source: "graph", ref: $0.file)
            }
            Self.trace("brainstorm graph search board=\(boardID.uuidString.prefix(8)) hits=\(facts.count)")
            BrainstormStore.shared.update(board: boardID, only: id) { session in
                for fact in facts where !session.found.contains(fact) { session.found.append(fact) }
            }
            self?.renderBrainstormDoc(boardID: boardID)
        }
    }

    // MARK: Background runs (read-only)

    /// A loop's read-only job: it mints no working island and says nothing.
    func loopLookUp(_ job: (line: String, howTo: String?), words: String, boardID: UUID) -> WorkRun? {
        manager.run(BoardJob(boardID: boardID, words: [words], job: job.line, howTo: job.howTo, purpose: .author,
                             writes: false))
    }

    func startFactRuns(boardID: UUID, pack: PresentationSkill) {
        guard let session = BrainstormStore.shared.session(board: boardID), session.isLive else { return }
        let started = Set(session.factRuns.map(\.questionID))
        let room = max(0, session.factRunsMax - session.factRuns.count)
        for question in session.factQuestions.filter({ !started.contains($0.id) }).prefix(room) {
            guard let job = pack.presentation.job("look_first", filling: ["question": question.ask]),
                  let run = loopLookUp(job, words: session.request, boardID: boardID) else { return }
            BrainstormStore.shared.update(board: boardID, only: session.id) { session in
                session.factRuns.append(.init(questionID: question.id, runID: run.id, taskID: run.taskID))
            }
            Self.trace("brainstorm facts started board=\(boardID.uuidString.prefix(8)) question=\(question.id)"
                       + " run=\(run.id.uuidString.prefix(8)) purpose=author read_only=yes")
        }
    }

    func startBuilderCheck(boardID: UUID, pack: PresentationSkill) {
        renderBrainstormDoc(boardID: boardID)
        guard let session = BrainstormStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return }
        // Never in the default workspace; waits for the folder while that question is out.
        let noProject = manager.hasNoProject(boardID: boardID)
        if noProject, let folder = session.question(QuestionLoop.projectFolderID), !folder.parked {
            Self.trace("brainstorm builder check waiting board=\(boardID.uuidString.prefix(8)) reason=no-project")
            return
        }
        let doc = session.docID.flatMap { coordinator.editableMarkdown($0) } ?? ""
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd ?? ""
        let job = noProject ? nil : pack.presentation.job("builder_check", filling: [
            "doc": doc, "max": "\(session.builderQuestionsMax)", "folder": folder,
            "card": Self.builderCheckCard(session)])
        guard let job, let run = loopLookUp(job, words: session.request, boardID: boardID) else {
            BrainstormStore.shared.update(board: boardID, only: session.id) { session in
                session.builderCheck.ended = .skipped
                session.advance()
                session.advance()
            }
            Self.trace("brainstorm builder check \(noProject ? "skipped" : "failed") board=\(boardID.uuidString.prefix(8))"
                       + " reason=\(noProject ? "no-project" : "not started")")
            renderBrainstorm(boardID: boardID)
            announceBrainstormNext(boardID: boardID, prefix: "Brainstorm: the design doc is drafted.")
            return
        }
        BrainstormStore.shared.update(board: boardID, only: session.id) { session in
            session.builderCheck.runID = run.id
            session.builderCheck.taskID = run.taskID
            session.advance()
        }
        Self.trace("brainstorm builder check started board=\(boardID.uuidString.prefix(8)) run=\(run.id.uuidString.prefix(8))"
                   + " doc=\(doc.count)ch purpose=author read_only=yes")
        renderBrainstorm(boardID: boardID)
    }

    /// The card's questions and answers go in the prompt so the check does not re-ask open ones.
    static func builderCheckCard(_ session: BrainstormSession) -> String {
        let lines = session.askable.map { question in
            "- " + question.ask + " " + (question.answer.map { "Answered: " + $0 } ?? "Open.")
        }
        return lines.isEmpty ? "(none)" : lines.joined(separator: "\n")
    }

    func brainstormRunEvent(_ event: RunEvent) -> Bool {
        let run: WorkRun
        switch event {
        case let .started(r), let .agent(r, _), let .answered(r, _), let .failed(r, _), let .cancelled(r): run = r
        }
        guard let session = BrainstormStore.shared.session(task: run.taskID) else { return false }
        let boardID = session.board
        let report: String?
        switch event {
        case .started, .agent: return true
        case let .answered(_, answer): report = answer.detail.isEmpty ? answer.spoken : answer.detail
        case .failed, .cancelled: report = nil
        }
        if session.builderCheck.taskID == run.taskID {
            // A check landing after approval or hand-off adds nothing.
            guard session.builderCheck.isOpen else { return true }
            // After the send, the check's questions never reopen the loop; they go to the agent run.
            guard session.phase != .approved, session.phase != .handedOff else {
                BrainstormStore.shared.update(board: boardID, only: session.id) { $0.builderCheck.ended = .landed }
                brainstormCheckAfterSend(report.map(Self.builderQuestions) ?? [], boardID: boardID)
                return true
            }
            var added = 0
            let questions = report.map(Self.builderQuestions) ?? []
            let updated = BrainstormStore.shared.update(board: boardID, only: session.id) { session in
                session.builderCheck.ended = report == nil ? .failed : .landed
                added = session.addBuilderQuestions(questions)
                session.advance()
            }
            Self.trace("brainstorm builder check \(report == nil ? "failed" : "landed") board=\(boardID.uuidString.prefix(8))"
                       + " questions=\(questions.count) added=\(added)")
            renderBrainstorm(boardID: boardID)
            if let updated, !updated.waiting {
                if added > 0 {
                    voice.announceMilestone(boardID: boardID, context: "Brainstorm: " + LoopVoice.builderFound(added),
                                           needsAnswers: added)
                } else {
                    announceBrainstormNext(boardID: boardID, prefix: report == nil
                        ? "Brainstorm: the builder check did not finish."
                        : "Brainstorm: the builder check found nothing a builder would have to guess.")
                }
            }
            return true
        }
        guard let fact = session.factRuns.first(where: { $0.taskID == run.taskID }) else { return true }
        BrainstormStore.shared.update(board: boardID, only: session.id) { session in
            if let report { session.found(fact.questionID, answer: report) }
        }
        Self.trace("brainstorm facts landed board=\(boardID.uuidString.prefix(8)) question=\(fact.questionID)"
                   + " ok=\(report != nil)")
        renderBrainstorm(boardID: boardID)
        return true
    }

    /// Questions go to the agent run (stated calls while it prepares, notes once it runs), never to the person.
    func brainstormCheckAfterSend(_ found: [(ask: String, recommended: String)], boardID: UUID) {
        guard !found.isEmpty else {
            Self.trace("brainstorm builder check landed after send board=\(boardID.uuidString.prefix(8)) questions=0")
            return
        }
        let items = found.map { AgentRunSession.BuilderQuestion(ask: $0.ask, kind: .minor, answer: $0.recommended) }
        var outcome = "no-agent-run"
        let run = AgentRunStore.shared.update(board: boardID) { run in
            if run.isPreparing {
                _ = run.applyBuilderCheck(items)
                outcome = "stated"
            } else if run.workRunID == nil, let notes = AgentRunSession.builderNotes(items) {
                run.pendingBuilderNotes = notes
                outcome = "pending-bind"
            }
        }
        if let run, !run.isPreparing, run.workRunID != nil, let taskID = run.workTaskID, let notes = AgentRunSession.builderNotes(items) {
            outcome = "notes \(manager.lookups.send(.refine(notes, by: WorkTask.person), to: taskID))"
        }
        if run?.isPreparing == true { renderAgentRunIsland(boardID: boardID) }
        Self.trace("brainstorm builder check landed after send board=\(boardID.uuidString.prefix(8))"
                   + " questions=\(found.count) outcome=\(outcome)")
    }

    func dropBrainstormBuilderCheck(boardID: UUID, reason: String) {
        guard let session = BrainstormStore.shared.session(board: boardID), session.builderCheck.isOpen,
              let runID = session.builderCheck.runID else { return }
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.builderCheck.ended = .failed }
        manager.lookups.cancel(runID)
        Self.trace("brainstorm builder check dropped reason=\(reason) board=\(boardID.uuidString.prefix(8))"
                   + " run=\(runID.uuidString.prefix(8)) phase=\(session.phase.rawValue)")
    }

    func announceBrainstormNext(boardID: UUID, prefix: String) {
        guard let session = BrainstormStore.shared.session(board: boardID), session.isLive else { return }
        voice.announceMilestone(boardID: boardID, context: prefix + " " + session.nextTask)
        showBrainstormDocIfPointed(boardID: boardID)
    }

    nonisolated static func builderQuestions(_ report: String) -> [(ask: String, recommended: String)] {
        report.components(separatedBy: .newlines).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "-*• "))
            guard text.hasPrefix("Q:") else { return nil }
            let parts = text.dropFirst(2).components(separatedBy: "| Recommended:")
            let ask = parts[0].trimmingCharacters(in: .whitespaces)
            guard !ask.isEmpty else { return nil }
            let recommended = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "Decide and state it."
            return (ask, recommended.isEmpty ? "Decide and state it." : recommended)
        }
    }

    // MARK: Approval and hand-off

    /// Saved off the main actor, never over a file Bicycle did not write for this brainstorm.
    func approveBrainstorm(boardID: UUID, by: String) {
        guard let session = BrainstormStore.shared.session(board: boardID),
              let coordinator = canvasRegistry.coordinator(for: boardID),
              let docID = session.docID, let doc = coordinator.editableDocument(docID) else {
            Self.trace("brainstorm approve ignored board=\(boardID.uuidString.prefix(8)) reason=no doc")
            return
        }
        guard session.approvedVersion != doc.version else { return }
        let markdown = doc.markdown
        let title = "Design: " + session.topic
        let previous = session.designPath
        BrainstormStore.shared.update(board: boardID, only: session.id) { session in
            session.approvedVersion = doc.version
            session.approvedAt = Date()
            session.approvedBy = by
            session.approvedMarkdown = markdown
            if session.phase != .approved {
                session.phase = .approval
                session.advance()
            }
        }
        coordinator.setApproved(docID, version: doc.version)
        Self.trace("brainstorm approved board=\(boardID.uuidString.prefix(8)) version=\(doc.version) by=\(by)")
        renderBrainstormIsland(boardID: boardID)
        guard let folder = manager.boards.first(where: { $0.id == boardID })?.cwd, !folder.isEmpty else {
            BrainstormStore.shared.update(board: boardID, only: session.id) { $0.writeFailed = true }
            Self.trace("brainstorm design file not written board=\(boardID.uuidString.prefix(8)) reason=no folder")
            renderBrainstormIsland(boardID: boardID)
            return
        }
        let relative = previous ?? BrainstormDoc.relativePath(topic: session.topic)
        let text = BrainstormDoc.fileText(title: title, markdown: markdown)
        let id = session.id
        let version = doc.version
        Task { [weak self] in
            let written = await Task.detached(priority: .utility) {
                // Never over an existing file, this brainstorm's own earlier approval included.
                Self.writeDesign(text, folder: folder, relative: relative, rewrite: false)
            }.value
            guard let self else { return }
            BrainstormStore.shared.update(board: boardID, only: id) { session in
                session.designPath = written
                session.writeFailed = written == nil
            }
            if let written {
                Self.trace("brainstorm design file written path=\(written) bytes=\(text.utf8.count)")
                coordinator.setApproved(docID, version: version, status: "Approved v\(version) · saved to \(written)")
            } else {
                Self.trace("brainstorm design file not written board=\(boardID.uuidString.prefix(8)) reason=write failed")
            }
            self.renderBrainstormIsland(boardID: boardID)
        }
    }

    nonisolated static func writeDesign(_ text: String, folder: String, relative: String, rewrite: Bool) -> String? {
        guard relative.hasPrefix("docs/designs/"), !relative.contains("..") else { return nil }
        let manager = FileManager.default
        let root = URL(fileURLWithPath: folder)
        let directory = root.appendingPathComponent("docs/designs", isDirectory: true)
        do { try manager.createDirectory(at: directory, withIntermediateDirectories: true) } catch { return nil }
        var path = relative
        if !rewrite {
            let base = (relative as NSString).deletingPathExtension
            var n = 2
            while manager.fileExists(atPath: root.appendingPathComponent(path).path) {
                path = "\(base)-\(n).md"
                n += 1
                if n > 99 { return nil }
            }
        }
        do {
            try Data(text.utf8).write(to: root.appendingPathComponent(path), options: rewrite ? .atomic : .withoutOverwriting)
        } catch {
            return nil
        }
        return path
    }

    /// Whether the brainstorm was handed off.
    @discardableResult
    func handOffBrainstorm(boardID: UUID, fromApproved: Bool) -> Bool {
        guard let session = BrainstormStore.shared.session(board: boardID) else { return false }
        if fromApproved, session.phase != .approved {
            Self.trace("brainstorm handoff refused board=\(boardID.uuidString.prefix(8)) reason=not approved")
            return false
        }
        renderBrainstormDoc(boardID: boardID)
        let markdown = session.docID.flatMap { canvasRegistry.coordinator(for: boardID)?.editableMarkdown($0) } ?? ""
        let handoff = BrainstormHandoff.from(BrainstormStore.shared.session(board: boardID) ?? session, markdown: markdown)
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.phase = .handedOff }
        renderBrainstormIsland(boardID: boardID)
        // The handed-off agent run dispatches once its plan is written. It asks only what the
        // work cannot start without. Its words are the person's; the goal is Bicycle's reading.
        openAgentRun(request: handoff.request, boardID: boardID, design: handoff)
        let run = AgentRunStore.shared.session(board: boardID)
        BrainstormStore.shared.update(board: boardID, only: session.id) { $0.handedOffRun = run?.id }
        Self.trace("brainstorm handoff board=\(boardID.uuidString.prefix(8)) agent_run=\(run?.id.uuidString.prefix(8) ?? "none")"
                   + " decisions=\(handoff.decisions.count) open=\(handoff.openQuestions.count) approved=\(fromApproved)"
                   + " dispatch=at-once questions=none")
        return true
    }

    func sendBrainstormClick(_ words: String, docID: SurfaceID, boardID: UUID) {
        Trace.line("brainstorm doc button id=\(docID) words=\(words)")
        Task { [weak self] in
            guard let self else { return }
            let session = self.manager.boards.first { $0.id == boardID }.flatMap { self.manager.session(for: $0) }
            if await self.voice.sendClick(words, originIslandID: docID, session: session) { return }
            Trace.line("brainstorm doc button not put: no conversation or typed-turn lane id=\(docID)")
            self.canvasRegistry.coordinator(for: boardID)?.hosts.existingHost(for: docID)?
                .send(.setStatus("Could not send: start Talk or open this board’s agent session."))
        }
    }
}

/// Writes each loop call's input and raw replies to `~/.canvas-mac/boards/<board>/brainstorm-calls/`; keeps the last `keep`.
enum LoopCallLog {
    static let folderName = "brainstorm-calls"
    static let keep = 20

    struct Attempt: Sendable {
        var sent: String
        var reply: String?
        var error: String?
    }

    static func file(boardID: UUID, role: String, at: Date = Date()) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let name = formatter.string(from: at) + "-" + role.replacingOccurrences(of: "/", with: "-") + ".md"
        return SupportDirectories.boardsDirectory.appendingPathComponent(boardID.uuidString, isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true).appendingPathComponent(name)
    }

    static func write(_ file: URL, title: String, boardID: UUID, role: String, started: Date,
                      instructions: String, material: String, attempts: [Attempt], outcome: String?) async {
        let text = markdown(title: title, boardID: boardID, role: role, started: started, instructions: instructions,
                            material: material, attempts: attempts, outcome: outcome)
        await Task.detached(priority: .utility) {
            let manager = FileManager.default
            let folder = file.deletingLastPathComponent()
            do {
                try manager.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data(text.utf8).write(to: file, options: .atomic)
            } catch {
                AppModel.trace("loop call log not written path=\(file.path) error=\(error)")
                return
            }
            let names = ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? [])
                .filter { $0.hasSuffix(".md") }.sorted()
            for name in names.dropLast(keep) {
                try? manager.removeItem(at: folder.appendingPathComponent(name))
            }
        }.value
    }

    static func markdown(title: String, boardID: UUID, role: String, started: Date, instructions: String,
                         material: String, attempts: [Attempt], outcome: String?) -> String {
        func block(_ text: String) -> String { "~~~~~\n" + text + "\n~~~~~" }
        var parts = ["# " + title,
                     "- board: \(boardID.uuidString)\n- role: \(role)\n- started: \(ISO8601DateFormatter().string(from: started))"
                        + "\n- outcome: \(outcome ?? "running")",
                     "## Instructions\n\n" + block(instructions)]
        if attempts.isEmpty {
            parts.append("## Material\n\n" + block(material))
        }
        for (index, attempt) in attempts.enumerated() {
            parts.append("## Material, attempt \(index + 1)\n\n" + block(attempt.sent))
            if let reply = attempt.reply { parts.append("## Reply, attempt \(index + 1)\n\n" + block(reply)) }
            if let error = attempt.error { parts.append("## Error, attempt \(index + 1)\n\n" + block(error)) }
        }
        return parts.joined(separator: "\n\n") + "\n"
    }
}
