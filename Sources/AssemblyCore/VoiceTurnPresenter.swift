import Base
import RuntimeCore
import KnowledgeBase
import Compose
import Stage
import Foundation

@MainActor
public final class VoiceTurnPresenter {
    private let sessions: any SessionHosting
    public let presentation: VoiceTurnPresentation

    public init(sessions: any SessionHosting, followUps: FollowUpDriver, authoring: AuthoringCoordinator,
                outcomes: any VoiceTurnIslandOutcomes, boardContext: BoardContextProvider,
                registry: CanvasCoordinatorRegistry, whiteboard: any WhiteboardDrawing) {
        self.sessions = sessions
        presentation = VoiceTurnPresentation(
            followUps: followUps, authoring: authoring, outcomes: outcomes, boardContext: boardContext,
            whiteboard: whiteboard, sketchFocus: RegistrySketchFocusing(registry: registry))
    }

    public func presentIsland(sessionID: String, request: PresentationRequest, turns: [ConversationMessage]) {
        let sessions = sessions
        presentation.presentIsland(sessionID: sessionID, scope: { sessions.conversationScope(sessionID: sessionID) },
                                   request: request, turns: turns)
    }

    public func presentWhiteboard(sessionID: String, request: PresentationRequest,
                                  turns: [ConversationMessage]) {
        let sessions = sessions
        presentation.presentWhiteboard(scope: { sessions.conversationScope(sessionID: sessionID) },
                                       request: request, turns: turns)
    }
}

struct RegistrySketchFocusing: SketchFocusing {
    let registry: CanvasCoordinatorRegistry

    func focusSketch(boardID: UUID) async {
        await RegistrySketchFocus(registry: registry, boardID: boardID).focusSketch()
    }

    func focusDrawing(boardID: UUID, around parts: [String]) async {
        await RegistrySketchFocus(registry: registry, boardID: boardID).focusDrawing(around: parts)
    }
}
