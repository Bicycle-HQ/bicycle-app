import Base
import Compose
import Work
import Foundation
import Runtime

// One background call per pasted PR (`PastePlanRunner`, shared with the web host).

extension AppModel {
    func startPastePlan(_ pr: PullRequestRef, boardID: UUID, cardIsland: String) {
        let store = PullRequestMaterialStore.shared
        let repoPath = manager.boards.first { $0.id == boardID }?.cwd
        let prepareOverview: @MainActor @Sendable (PresentationPlan, String) -> Void = { [weak self] plan, prose in
            // The overview is written now and placed when the person accepts or asks.
            let started = self?.followUps.prepareCodeChangeOverview(boardID: boardID, plan: plan, prose: prose) { ms, kept in
                if kept { store.noteOverview(pr: pr, board: boardID, islandMs: ms) }
                Trace.line("paste overview: island written ahead pr=\(pr.shortName) ms=\(ms) kept=\(kept)")
            } ?? false
            if !started { Trace.line("paste overview: island not written ahead pr=\(pr.shortName)") }
            // The island was written before the plan landed: the plan fills its sections in place.
            if !started {
                self?.followUps.fillIslandFromLatePlan(boardID: boardID, plan: plan, prose: prose, pr: pr.shortName) {
                    [weak self] island in
                    self?.loopNarrator.walkAfterLateMaterial(boardID: boardID, island: island) ?? "no reason=no narrator"
                }
            }
        }
        let holdRecord: @MainActor @Sendable (SourceRecord, Int) -> Void = { [weak self] record, ms in
            self?.holdSourceRecord(record, ms: ms, boardID: boardID)
        }
        PastePlanRunner.start(pr, boardID: boardID, cardIsland: cardIsland,
                              makeCall: { await LivePastePlanCall.make(repoPath: repoPath) },
                              holdRecord: holdRecord, prepareOverview: prepareOverview)
    }

    // MARK: - N3: a finished work run hands its diff to a skill

    /// From `x-bicycle.run.on_done`: Jev's pick at the floor, else `general`. `nil` when there is no hand-off or no diff skill.
    static func handOffSkill(for run: WorkRun) -> PresentationSkill? {
        let registry = PresentationSkillRegistry.shared
        guard run.scope.boardID != nil, registry.skillRun(forRun: run.id) == nil, run.presentation?.twoWay == nil
        else { return nil }
        var picked = run.presentation?.skill.flatMap { pick in
            pick.confidence >= PresentationSkill.confidenceFloor ? registry.skill(pick.value, repo: run.cwd) : nil
        } ?? registry.general(repo: run.cwd)
        // The agent run pack names no hand-off of its own; its diff opens as the general skill's does.
        if picked.presentsLoop { picked = registry.general(repo: run.cwd) }
        let contract = picked.presentation.run
        guard contract.handOffIf == PresentationSkill.diffSubject, let target = contract.presentWith,
              let skill = registry.skill(target, repo: run.cwd), skill.subjects.contains(PresentationSkill.diffSubject)
        else { return nil }
        return skill
    }

    /// Waits one main-actor turn: the run joins its board task after `start` returns.
    func workRunStarted(_ run: WorkRun) {
        guard Self.handOffSkill(for: run) != nil, !run.cwd.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self, self.manager.lookups.canChangeFiles(run) else {
                Trace.line("skill hand-off baseline skipped run=\(run.id.uuidString.lowercased().prefix(8))"
                           + " reason=the run cannot change files")
                return
            }
            let cwd = run.cwd
            let runID = run.id
            Task { @MainActor [weak self] in
                let baseline = await Task.detached(priority: .utility) { WorkTreeSnapshot.baseline(cwd: cwd) }.value
                guard let baseline else { return }
                self?.workBaselines[runID] = baseline
            }
        }
    }

    /// A run's change is only the files it touched; deck runs and ambiguous runs are not handed off.
    func workRunAnswered(_ run: WorkRun, answer: LookupAnswer) {
        let baseline = workBaselines.removeValue(forKey: run.id)
        guard let skill = Self.handOffSkill(for: run), let boardID = run.scope.boardID else { return }
        let runTag = run.id.uuidString.lowercased().prefix(8)
        guard let baseline else {
            Trace.line("skill hand-off skipped run=\(runTag) reason=no_baseline (touched files unknown)")
            return
        }
        if let deck = Self.deckRunReason(run, answer: answer) {
            Trace.line("skill hand-off skipped run=\(runTag) reason=\(deck)")
            return
        }
        let cwd = run.cwd
        Task { @MainActor [weak self] in
            let change = await Task.detached(priority: .utility) { WorkTreeSnapshot.change(since: baseline, cwd: cwd) }.value
            guard change.touchedKnown else {
                Trace.line("skill hand-off skipped run=\(runTag) reason=touched_files_unknown")
                return
            }
            guard !change.touched.isEmpty else {
                Trace.line("skill hand-off skipped run=\(runTag) reason=no_writes_in_cwd")
                return
            }
            self?.handOff(change, to: skill, run: run, answer: answer, boardID: boardID)
        }
    }

    static func deckRunReason(_ run: WorkRun, answer: LookupAnswer) -> String? {
        if answer.recipe?.kind == .openSlide { return "deck_run_open_slide_recipe" }
        let slides = SlidesWorkspace.shared.folder.standardizedFileURL.path
        func inSlides(_ path: String?) -> Bool {
            guard let path, path.hasPrefix("/") else { return false }
            let standard = URL(fileURLWithPath: path).standardizedFileURL.path
            return standard == slides || standard.hasPrefix(slides + "/")
        }
        if inSlides(run.cwd) { return "deck_run_cwd_in_slides_workspace" }
        if inSlides(answer.recipe?.cwd) { return "deck_run_writes_in_slides_workspace" }
        return nil
    }

    func handOff(_ made: WorkTreeSnapshot.Change, to skill: PresentationSkill, run: WorkRun, answer: LookupAnswer,
                 boardID: UUID) {
        let runTag = run.id.uuidString.lowercased().prefix(8)
        let diff = made.diff
        guard !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Trace.line("skill hand-off none run=\(runTag) reason=no diff")
            return
        }
        let revision = PresentationSkillRegistry.DeepSubject.revision(ofDiff: diff)
        let change = PullRequestRef.localChange(cwd: run.cwd, branch: made.branch, kind: made.kind)
        let card = "change-\(revision)"
        PullRequestMaterialStore.shared.setDiff(diff, pr: change, board: boardID)
        // Agent-run work is reviewed against its brief, so the text starts with the brief.
        var text = answer.detail
        if let agentRun = AgentRunStore.shared.session(board: boardID), agentRun.workRunID == run.id {
            text = AgentRunFigure.reviewPreface(agentRun, changed: made.touched) + "\n\nThe agent's report:\n" + text
            Trace.line("skill hand-off run=\(runTag) brief=agent-run preface=said-vs-built touched=\(made.touched.count)")
        }
        let contents = PastedContentStore.shared
        contents.expect(.host, islandID: card)
        _ = contents.finish(.host, islandID: card, .read(title: String(run.result.name.prefix(160)),
                                                          text: PastedContent.clipped(text, to: 12_000),
                                                          via: "work run"))
        let registry = PresentationSkillRegistry.shared
        registry.setLocalChange(change, board: boardID)
        registry.setBoardContext(skill, plan: nil, board: boardID)
        registry.setSubject(PresentationSkill.subjectKey(pullRequest: change.shortName), board: boardID)
        // "What did you change?" is answered from this report, not by a second agent.
        registry.noteChangeReport(run: run.id, subject: .init(board: boardID, subject: change.shortName,
                                                              revision: revision, skill: skill.tag))
        Trace.line("skill hand-off run=\(runTag) to=\(skill.tag) subject=\(change.shortName) kind=\(made.kind.rawValue)"
                   + " touched_files=\(made.touched.count) diff_chars=\(diff.count) board=\(boardID.uuidString.prefix(8))")
        startPastePlan(change, boardID: boardID, cardIsland: card)
        // A run that changed code puts its code map on the board without being asked.
        _ = stagingFactory.changeMaps?.run(.build(change, walk: false), boardID: boardID, narrator: nil)
        // No opening offer for a change a background run made on the side.
        Trace.line("paste opening: not raised pr=\(change.shortName) run=\(runTag) reason=change made by a background run")
    }
}
