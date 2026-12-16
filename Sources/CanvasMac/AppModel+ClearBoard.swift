import Base
import Compose
import Foundation
import Stage
import Work

// Clear Board leaves a blank slate; nothing survives.

extension AppModel {
    /// App state is reset first, while the canvas is still registered so its island ids can be read.
    func clearBoard(_ board: Board, memory: Bool) {
        dispatchLauncher.cancelLookupDispatch(onSessionID: board.sessionID)
        resetBoardState(board)
        manager.clearBoard(board, memory: memory)
    }

    /// Every new per-board store must be cleared here (or in `SessionManager.clearBoard` when the manager owns it) and counted in the trace line.
    func resetBoardState(_ board: Board) {
        let boardID = board.id

        // Read before the canvas is unregistered, so state keyed by island id is forgotten too.
        var islands = Set(canvasRegistry.coordinator(for: boardID)?.canvas.islands.map(\.id) ?? [])

        var loops: [String] = []
        if let session = BrainstormStore.shared.session(board: boardID) {
            dropBrainstormBuilderCheck(boardID: boardID, reason: "board clear")
            for fact in session.factRuns { manager.lookups.cancel(fact.runID) }
            islands.formUnion([session.islandID, session.docID].compactMap { $0 })
            BrainstormStore.shared.close(board: boardID)
            loops.append("brainstorm")
        }
        if let session = DecisionStore.shared.session(board: boardID) {
            if let workflow = session.workflowID, workflowRunner.workflowID == workflow, workflowRunner.isRunning {
                workflowRunner.stopWorkflow()
            }
            if let island = session.islandID { islands.insert(island) }
            DecisionStore.shared.close(board: boardID)
            loops.append("decision")
        }
        if let session = AgentRunStore.shared.session(board: boardID) {
            dropAgentRunBuilderCheck(boardID: boardID, reason: "board clear")
            if let island = session.islandID { islands.insert(island) }
            AgentRunStore.shared.close(board: boardID)
            loops.append("agent_run")
        }
        let feedAlerts = agentRunBoardFeed.forget(board: boardID)

        loopNarrator.forget(boardID: boardID)
        if let player = stagingFactory.forget(boardID: boardID) {
            Task { await player.stop() }
        }
        whiteboardProcess.forget(boardID: boardID)
        let scripts = whiteboardScripts.forget(board: boardID.uuidString)
        sketchWalkWaiting[boardID] = nil

        // The agent runs themselves are cancelled by `SessionManager.clearBoard`.
        let subjects = Set([PresentationSkillRegistry.shared.subject(board: boardID)].compactMap { $0 })
        let authoringStopped = authoring.stopJobs(onBoard: boardID)
        let followUpState = followUps.forget(boardID: boardID, islands: islands, subjects: subjects)

        let generalPlans = GeneralPlanStore.shared.remove(board: boardID)
        let skillState = PresentationSkillRegistry.shared.forget(board: boardID, islands: islands)
        CodebaseSourceStore.shared.set(nil, board: boardID)
        let pastedPR = PullRequestMaterialStore.shared.remove(board: boardID)
        if let record = SourceRecordStore.shared.record(board: boardID) {
            SourceLayerLedger.shared.forget(record: record.id)
        }
        let islandState = PastedContentStore.shared.forget(islands: islands)
            + ExchangeRecordStore.shared.forget(islands: islands)
            + IslandPageTitles.shared.forget(islands: islands)
        for island in islands { WalkCaptionLedger.shared.forget(owner: island) }
        for island in islands {
            briefOrigins[island] = nil
            briefChosenVerbs.remove(island)
            sendingBriefs.remove(island)
        }

        let milestones = voice.dropHeldMilestones(boardID: boardID)
        let reports = reportStore.forget(board: boardID)
        let replay = ChatReplayBoards.shared.forget(boardID)

        Trace.line("board cleared app state board=\(boardID.uuidString)"
                   + " loops=\(loops.isEmpty ? "none" : loops.joined(separator: ","))"
                   + " islands=\(islands.count) authoring_stopped=\(authoringStopped)"
                   + " follow_up_state=\(followUpState) general_plans=\(generalPlans) skill_state=\(skillState)"
                   + " pasted_pr=\(pastedPR ? 1 : 0) island_state=\(islandState) walk_scripts=\(scripts)"
                   + " milestones=\(milestones) agent_run_alerts=\(feedAlerts) reports=\(reports)"
                   + " replay=\(replay ? 1 : 0)")
    }
}
