import Base
import Decide
import Stage
import Foundation

@MainActor
public protocol SpeechState: AnyObject {
    /// Polled every 100 ms.
    var isSpeaking: Bool { get }
    var isTurnInProgress: Bool { get }
}

@MainActor
public protocol EventSinkHost: AnyObject {
    var eventSink: any EventSink { get }
}

/// Island cues move the walk cursor; whiteboard edits go to the edit responder and reach the decider as `Event.change`.
@MainActor
public final class BoardEventRouter: BoardEventObserver {
    private let walkRegistry: WalkRegistry
    private let narrator: LoopNarrator
    private weak var voice: (any SpeechState)?
    public let editResponder: BoardEditResponder
    /// At the end of a drawing period the app notes each linked task.
    public var onDrawingPeriodEnded: (@MainActor (UUID, EditResponseGate.Response) -> Void)? {
        get { drawingEnded.handler }
        set { drawingEnded.handler = newValue }
    }
    private let drawingEnded: DrawingEndedHook

    /// `drawingWait` (seconds) is read when a drawing period starts.
    public init(walkRegistry: WalkRegistry, narrator: LoopNarrator, voice: any SpeechState,
                 registry: CanvasCoordinatorRegistry, events: any EventSinkHost,
                 drawingWait: @escaping @MainActor () -> TimeInterval = { EditResponseGate.defaultWait }) {
        self.walkRegistry = walkRegistry
        self.narrator = narrator
        self.voice = voice
        let drawingEnded = DrawingEndedHook()
        self.drawingEnded = drawingEnded
        editResponder = BoardEditResponder(
            talking: { [weak voice] in voice?.isTurnInProgress ?? false },
            wait: drawingWait,
            drawing: { [registry] boardID, drawing in
                registry.coordinator(for: boardID)?.drawingPeriod = drawing
            },
            respond: { [weak events, registry] boardID, response in
                guard let events else { return }
                let coordinator = registry.coordinator(for: boardID)
                coordinator?.personEditNotes = [response.primary.address: response.words]
                coordinator?.personDrawingWords = response.heard
                events.eventSink.receive(.change(response.primary.address, by: .localPerson, response.primary.kind,
                                                 EditResponseGate.urgency))
                drawingEnded.handler?(boardID, response)
            })
    }

    public func boardEvent(_ event: BoardEvent, board boardID: UUID) {
        switch event {
        case let .islandCueShown(address):
            // One ordered intake (`WalkStore.send`): a task per event could run cues out of order.
            walkRegistry.store(for: boardID).send(.cue(address, for: .localPerson))
        case let .cuesReset(reason):
            // A barge-in puts the cursor back to the last block heard in full.
            let store = walkRegistry.store(for: boardID)
            store.send(.reset(reason, isSpeaking: voice?.isSpeaking ?? false,
                              lastBargeInAt: narrator.lastBargeInAt, now: Date()))
        case let .personEdited(edits):
            editResponder.record(edits, board: boardID)
        case let .speechKeptAsContext(words):
            editResponder.heard(words, board: boardID)
        case .answeredWhileDrawing:
            editResponder.answered(board: boardID)
        }
    }
}

@MainActor
private final class DrawingEndedHook {
    var handler: (@MainActor (UUID, EditResponseGate.Response) -> Void)?
}
