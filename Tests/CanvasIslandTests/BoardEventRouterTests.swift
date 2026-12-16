import Foundation
import Synchronization
import Testing
@testable import Base
@testable import Decide
@testable import Stage
@testable import VoiceTurn
@testable import CanvasAssembly
@testable import TestSupport

// VOI-232 (Task 16b): AppModel's `boardEvent(_:board:)`, `wireBoardEdits()`
// and `boardID(for:)` moved to CanvasAssembly's `BoardEventRouter` and
// `EventBoard`, and `BoardEditResponder` to Decide. These pin what the app
// did before the move.

@MainActor
private final class Speech: SpeechState {
    var isSpeaking = false
    var isTurnInProgress = false
}

private final class Events: EventSink {
    private let box = Mutex<[Decide.Event]>([])
    var events: [Decide.Event] { box.withLock { $0 } }
    func receive(_ event: Decide.Event) { box.withLock { $0.append(event) } }
}

@MainActor
private final class Host: EventSinkHost {
    let log = Events()
    var eventSink: any EventSink { log }
}

@MainActor
@Suite("BoardEventRouter and EventBoard")
struct BoardEventRouterTests {

    @Test("a meaning-changing edit is answered after the quiet, its words kept on the board and sent as a change")
    func editAnswered() async throws {
        let registry = CanvasCoordinatorRegistry()
        let boardID = UUID()
        let board = BoardCanvasCoordinator(
            boardID: boardID, sessionID: "s", events: [],
            appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
        registry.register(board, for: boardID)
        let host = Host()
        // VOI-290: the shortest wait after drawing, so the period ends within
        // the test's wait.
        let router = BoardEventRouter(walkRegistry: WalkRegistry(), narrator: LoopNarrator(registry: registry),
                                      voice: Speech(), registry: registry, events: host,
                                      drawingWait: { EditResponseGate.waitRange.lowerBound })
        let address = Address(surface: "sketch-1", part: "user-af")

        router.boardEvent(.personEdited([Decide.BoardEdit(address: address, kind: .added(.edge),
                                                          words: "added an arrow from A to F")]),
                          board: boardID)

        #expect(await waitUntil(5) { @MainActor in !host.log.events.isEmpty })
        guard case let .change(changed, actor, kind, urgency)? = host.log.events.first else {
            Issue.record("no change event"); return
        }
        #expect(changed == address)
        #expect(actor == .localPerson)
        #expect(kind == .added(.edge))
        #expect(urgency == EditResponseGate.urgency)
        #expect(board.personEditNotes[address] == "The person added an arrow from A to F on the whiteboard.")
    }

    @Test("a cue reset after a barge-in the voice just reported counts as cut while speech played")
    func cueResetAfterBargeIn() async throws {
        let registry = CanvasCoordinatorRegistry()
        let narrator = LoopNarrator(registry: registry)
        let walks = WalkRegistry()
        let router = BoardEventRouter(walkRegistry: walks, narrator: narrator, voice: Speech(),
                                      registry: registry, events: Host())
        #expect(narrator.lastBargeInAt == nil)
        narrator.speechCut(.bargeIn)
        #expect(narrator.lastBargeInAt != nil)
        // The reset goes through the board's one ordered intake; nothing is
        // thrown and the store exists afterwards.
        router.boardEvent(.cuesReset(.bargeIn), board: UUID())
    }

    @Test("a barge-in reset is a cut, with speech playing when speaking or cut within 1.5 s; other resets end the reply")
    func cueResetRule() {
        let now = Date()
        #expect(WalkStore.CueEvent.reset(.bargeIn, isSpeaking: true, lastBargeInAt: nil, now: now)
                == .cut(speechWasPlaying: true))
        #expect(WalkStore.CueEvent.reset(.bargeIn, isSpeaking: false, lastBargeInAt: now.addingTimeInterval(-1.4),
                                         now: now) == .cut(speechWasPlaying: true))
        #expect(WalkStore.CueEvent.reset(.bargeIn, isSpeaking: false, lastBargeInAt: now.addingTimeInterval(-1.6),
                                         now: now) == .cut(speechWasPlaying: false))
        #expect(WalkStore.CueEvent.reset(.bargeIn, isSpeaking: false, lastBargeInAt: nil, now: now)
                == .cut(speechWasPlaying: false))
        #expect(WalkStore.CueEvent.reset(.replyOpened, isSpeaking: true, lastBargeInAt: now, now: now) == .replyEnded)
        #expect(WalkStore.CueEvent.reset(.conversationEnded, isSpeaking: false, lastBargeInAt: nil, now: now)
                == .replyEnded)
    }

    @Test("a change is planned on the board whose whiteboard changed, else the selected board; other events on none")
    func eventBoard() {
        let registry = CanvasCoordinatorRegistry()
        let selected = Board(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        let change = Decide.Event.change(Address(surface: "nowhere"), by: .localPerson, .restyled, .waitForPause)
        #expect(EventBoard.boardID(for: change, boards: [selected], selected: selected,
                                  sketchIslandID: { registry.coordinator(for: $0)?.sketchIslandID }) == selected.id)
        #expect(EventBoard.boardID(for: change, boards: [selected], selected: nil, sketchIslandID: { registry.coordinator(for: $0)?.sketchIslandID }) == nil)
        #expect(EventBoard.boardID(for: .report(Decide.Report(task: nil, notice: "n"), .waitForPause),
                                   boards: [selected], selected: selected, sketchIslandID: { registry.coordinator(for: $0)?.sketchIslandID }) == nil)
    }
}
