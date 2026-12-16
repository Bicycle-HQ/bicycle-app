import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Stage
@testable import Compose

// The glue between the plan, the whiteboard presenter and the walk player, the narration's cues, and what a
// snapshot costs.

private actor SaidLog: Speaker {
    private(set) var said: [String] = []
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        return Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: .complete)])
    }
}

private final class FiredCues: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [Address] = []
    func append(_ address: Address) { lock.withLock { rows.append(address) } }
    var all: [Address] { lock.withLock { rows } }
}

/// A drawer that is never asked to draw: the steps here carry no edits.
private struct NoDrawer: CanvasDrawing {
    func draw(_ operations: [DrawOperation], cancellation: ProcessRunner.CancelToken?) async -> DrawOutcome {
        DrawOutcome(sentence: "", wrote: false)
    }
    func draw(_ operations: [DrawOperation], allowingClear: Bool,
              cancellation: ProcessRunner.CancelToken?) async -> DrawOutcome {
        DrawOutcome(sentence: "", wrote: false)
    }
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

@Suite("Walk glue (VOI-230 C)")
struct WalkGlueTests {

    private static let root = Address(surface: "sketch", part: "bfs")
    private static let steps = (0..<3).map { Address(surface: "sketch", part: "bfs-s\($0)") }

    @Test("a narration's cue marker is not spoken and fires on the drawing's element")
    func narrationCuesFire() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: [Self.steps[0]]), for: .localPerson)
        let speaker = SaidLog(), fired = FiredCues()
        let player = WalkPlayer(store: store, speaker: speaker, fireCue: { fired.append($0) },
                                charactersPerSecond: nil)
        await player.register(root: Self.root, steps: [
            WalkStepPlayback(address: Self.steps[0], narration: "⟨hl:queue⟩The queue holds A.", apply: { true }),
        ])
        #expect(await player.play(root: Self.root, from: 0) == .finished)
        #expect(await speaker.said == ["The queue holds A."])
        #expect(await eventually { fired.all == [Address(surface: "sketch", part: "queue")] })
    }

    @Test("a control on a walk that is not autoplaying plays one step")
    func oneStepWhenNotContinuous() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps), for: .localPerson)
        let speaker = SaidLog()
        let player = WalkPlayer(store: store, speaker: speaker)
        await player.register(root: Self.root, steps: Self.steps.indices.map { index in
            WalkStepPlayback(address: Self.steps[index], narration: "Step \(index).", apply: { true })
        })
        #expect(await player.play(root: Self.root, from: 1, continuous: false) == .finished)
        #expect(await speaker.said == ["Step 1."])
        #expect(await store.walk(root: Self.root, for: .localPerson)?.cursor == 1)
    }

    @Test("an adopted script's walk is pushed and, when it autoplays, played from step 1")
    func adoptedScriptAutoplays() async {
        let store = WalkStore()
        let speaker = SaidLog()
        let player = WalkPlayer(store: store, speaker: speaker)
        let script = WalkScript(drawingID: "sketch", steps: (1...2).map { number in
            WalkScript.Step(key: "s\(number)", narration: "Step \(number).", ops: [], operations: [],
                            address: Address(surface: "sketch", part: "n\(number)"))
        })
        await player.adopt(script, drawer: NoDrawer(), live: { nil }, autoplay: true, startOver: false)
        #expect(await store.walk(root: script.walk.root, for: .localPerson)?.steps == script.walk.steps)
        #expect(await eventually { await speaker.said == ["Step 1.", "Step 2."] })
    }

    @Test("a staged process plan makes the next whiteboard request step by step; a replay is a start over")
    func processIntent() {
        let intent = WhiteboardProcessIntent()
        #expect(intent.process(question: "how does BFS work?") == (false, nil, false))
        intent.record(autoplay: true)
        #expect(intent.process(question: "show me BFS in five steps") == (true, 5, false))
        #expect(intent.takeScriptAutoplay())
        #expect(intent.process(question: "animate it") == (true, nil, true), "no staged plan: a replay")
        #expect(WhiteboardProcessIntent.requestedSteps(in: "walk me through it in 7 steps") == 7)
        #expect(WhiteboardProcessIntent.requestedSteps(in: "the first step") == nil)
    }

    @Test("every turn start is told to the app")
    func turnStartHook() async {
        let provider = BoardContextProvider(registry: CanvasCoordinatorRegistry())
        let told = FiredCues()
        let board = UUID()
        provider.onTurnStarted = { id, _ in told.append(Address(surface: id.uuidString)) }
        await provider.turnStarted(boardID: board, messages: [], utterance: "next")
        #expect(told.all == [Address(surface: board.uuidString)])
    }

    @Test("a snapshot of a 20-island board is quick, and quicker again from the cache")
    func snapshotCost() {
        let text = (["root = Card([h" + (1...12).map { ", b\($0)" }.joined() + "])",
                     "h = CardHeader(\"Title\", \"Subtitle\")"]
                    + (1...12).map { "b\($0) = Prose(\"Paragraph number \($0) about the subject.\", [])" })
            .joined(separator: "\n")
        let objects = (0..<20).map { index in
            CanvasObject(id: "island-\(index)", kind: .island,
                         frame: BoardRect(x: Double(index * 500), y: 0, width: 400, height: 300), label: "Island \(index)",
                         author: .model,
                         island: .init(minimized: false, islandType: "openui",
                                       document: IslandDocument(text: text, status: .complete,
                                                                source: .authored(jobID: UUID(), model: "m"))))
        }
        let cache = BoardPlaceCache()
        let clock = ContinuousClock()
        var state = Decide.BoardState()
        let cold = clock.measure {
            state = AppBoardStateProvider.snapshot(objects: objects, islandInView: "island-3", subjectIsland: "island-5",
                                                   openTasks: [], walks: WalkStacks(), cache: cache)
        }
        let warm = clock.measure {
            _ = AppBoardStateProvider.snapshot(objects: objects, islandInView: "island-3", subjectIsland: "island-5",
                                               openTasks: [], walks: WalkStacks(), cache: cache)
        }
        print("board snapshot 20 islands: cold=\(cold) warm=\(warm) places=\(state.places.count)")
        #expect(state.places.count == AppBoardStateProvider.maxPlaces)
        #expect(state.subjectBlocks.count == 12)
        #expect(cold < .milliseconds(200))
        #expect(warm < cold)
    }
}
