import Base
import Runtime
import KnowledgeBase
import Perceive
import Stage
import Work
import Foundation

@MainActor
package protocol SessionVoice: AnyObject {
    func announceOutcome(_ card: OutcomeCard, boardID: UUID?) async
    func discardTypedTurns(sessionID: String)
    func endConversation(boundTo sessionID: String) async
    func endConversationIfNoLongerSelected(_ selected: String?) async
    func takeTypedTurn(_ text: String, session: AgentSession, repoPath: String) async
    func canTakeTypedTurn(repoPath: String) -> Bool
}

@MainActor
package protocol TransferRecording: AnyObject, Sendable {
    func recordTransfer(lane: DebugLineLane, source: String, destination: String, fields: [(String, String)])
}

/// Each closure is the one `AppModel.init` installed; `[weak self]` became a weak capture of the object reached.
@MainActor
package enum SessionWiring {

    /// Install after the banners, before the board index's launch warm.
    package static func installCompletion(manager: SessionManager, voice: any SessionVoice) {
        manager.onOutcomeResolved = { [weak voice] card, boardID in
            guard let voice else { return }
            Task { await voice.announceOutcome(card, boardID: boardID) }
        }
    }

    /// Install after the board context provider's hooks.
    package static func install(manager: SessionManager, voice: any SessionVoice, dispatch: DispatchService,
                                transfers: any TransferRecording) {
        // Here rather than in `SessionManager` because the panel is the app's.
        manager.onWorkingMemorySeeded = { [weak transfers] boardID, version, characters, trigger in
            Task { @MainActor in
                transfers?.recordTransfer(
                    lane: .memory,
                    source: "memory store",
                    destination: "voice model",
                    fields: [
                        ("board", boardID.uuidString.lowercased()),
                        ("version", String(version)),
                        ("chars", String(characters)),
                        ("trigger", trigger)
                    ]
                )
            }
        }
        // Teardown is async; the ask must happen before any store is touched, where `SessionManager` puts it.
        manager.endConversationForSession = { [weak voice] sessionID in
            guard let voice else { return }
            // Synchronously, before the rows are purged.
            voice.discardTypedTurns(sessionID: sessionID)
            Task { await voice.endConversation(boundTo: sessionID) }
        }
        // A typed message is a voice-model turn; the manager keeps image messages on the lookup lane.
        manager.typedTurn = { [weak voice] text, session in
            guard let voice else { return }
            Task { await voice.takeTypedTurn(text, session: session, repoPath: session.cwd) }
        }
        manager.typedTurnsAvailable = { [weak voice] session in
            voice?.canTakeTypedTurn(repoPath: session.cwd) ?? false
        }
        // A typed brief on a headless board takes the lookup lane: review sheet in Manual mode, straight out in Automatic.
        manager.typedBriefTakesLookupLane = { [weak dispatch] brief, verb, session in
            dispatch?.typedBrief(brief, verb: verb, session: session)
        }
    }

    /// `retrieval` is nil when there is no journal.
    package static func installBoardIndex(manager: SessionManager, voice: any SessionVoice,
                                          retrieval: BoardRetrievalService?,
                                          keywords: any RecognitionKeywordSource,
                                          boardShown: ((UUID?) -> Void)? = nil) {
        retrieval?.index.onProgress = { [weak manager] boardID, progress in
            Task { @MainActor in manager?.boardIndexProgressChanged(progress, boardID: boardID) }
        }
        manager.onSelectionChanged = { [weak manager, weak voice] selected in
            guard let manager else { return }
            // Resolved, not raw: comparing sidebar board uuids to session ids would end a live call on a view switch.
            let resolved = manager.sessionID(forSelection: selected)
            Task { await voice?.endConversationIfNoLongerSelected(resolved) }
            // Stops audio other boards are still saying.
            boardShown?(manager.selectedBoard?.id)
            manager.warmSelectedBoard(retrieval: retrieval, leavesWhenNone: true) { harness, cwd in
                keywords.refreshBoard(harness: harness, cwd: cwd)
            }
        }
        manager.warmSelectedBoard(retrieval: retrieval, leavesWhenNone: false) { harness, cwd in
            keywords.refreshBoard(harness: harness, cwd: cwd)
        }
        // The warms above only rescan boards whose index was built at creation.
        manager.onBoardCreated = { [weak manager] board in
            retrieval?.index.create(boardID: board.id, repoPath: board.indexRepoPath)
            guard let manager else { return }
            keywords.refreshBoard(harness: manager.keywordHarness(forSessionID: board.sessionID), cwd: board.cwd)
        }
        manager.onBoardMemoryCleared = { board in
            retrieval?.index.reset(boardID: board.id, repoPath: board.indexRepoPath)
        }
    }

    /// Turn start only holds the board's walk; the turn's plan decides whether it stops, pauses or
    /// goes on, so a noise turn ("ok") does not stop a walk.
    package static func installBoardContext(_ provider: BoardContextProvider, staging: BoardStagingFactory,
                                            whiteboardProcess: WhiteboardProcessIntent,
                                            registry: CanvasCoordinatorRegistry, runs: SessionManager) {
        provider.onTurnStarted = { [weak staging, whiteboardProcess] boardID, operationID in
            // The walk's owner does not change here.
            whiteboardProcess.turnStarted(boardID: boardID, operation: operationID)
            guard let player = await MainActor.run(body: { staging?.existingWalkPlayer(for: boardID) })
            else { return }
            await player.holdForTurn(operationID)
        }
        provider.flushNarration = { [registry] boardID in
            _ = await registry.coordinator(for: boardID)?.flushNarration(reason: .turnBoundary)
        }
        provider.runs = runs
    }
}
