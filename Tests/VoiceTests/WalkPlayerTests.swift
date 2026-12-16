import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Stage

// C, "Walk autoplay with interruption": each step is applied and narrated, the walk moves on when the
// narration played in full, and a cut pauses it at the last step the person heard.

/// A speaker that plays or cuts each utterance as scripted, in order.
private actor ScriptedSpeaker: Speaker {
    private var script: [Bool]
    private(set) var said: [String] = []

    init(cuts script: [Bool] = []) { self.script = script }

    func setCuts(_ cuts: [Bool]) { script = cuts }

    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        let cut = script.isEmpty ? false : script.removeFirst()
        let playbacks = utterance.parts.enumerated().map { index, part in
            UtterancePlayback(tag: UtteranceTag(id: index, owner: utterance.owner, text: part.text),
                              outcome: cut ? .cut : .complete)
        }
        return Heard(playbacks: playbacks)
    }
}

/// The order steps were applied in.
private actor AppliedLog {
    private(set) var steps: [Int] = []
    /// Steps whose apply reports the board drifted.
    var drifted: Set<Int> = []
    func append(_ step: Int) -> Bool { steps.append(step); return !drifted.contains(step) }
    func drift(_ step: Int) { drifted.insert(step) }
    /// -1 marks the reset batch.
    func reset() -> Bool { steps.append(-1); return true }
}

@Suite("Walk player (VOI-230 C)")
struct WalkPlayerTests {

    private static let root = Address(surface: "sketch", part: "bfs")
    private static let steps = (0..<3).map { Address(surface: "sketch", part: "bfs-s\($0)") }

    private static func harness(cuts: [Bool]) async -> (WalkPlayer, WalkStore, ScriptedSpeaker, AppliedLog) {
        let store = WalkStore()
        await store.push(Walk(root: root, steps: steps, autoplay: true), for: .localPerson)
        let speaker = ScriptedSpeaker(cuts: cuts)
        let applied = AppliedLog()
        let player = WalkPlayer(store: store, speaker: speaker)
        let narrations = ["Start at A.", "Visit B and C.", "Then D."]
        await player.register(root: root, steps: steps.indices.map { index in
            WalkStepPlayback(address: steps[index], narration: narrations[index],
                             apply: { await applied.append(index) })
        }, reset: { await applied.reset() })
        return (player, store, speaker, applied)
    }

    @Test("three steps autoplay in order, each applied before it is narrated")
    func autoplaysInOrder() async {
        let (player, store, speaker, applied) = await Self.harness(cuts: [])
        let outcome = await player.play(root: Self.root, from: 0)
        #expect(outcome == .finished)
        #expect(await applied.steps == [0, 1, 2])
        #expect(await speaker.said == ["Start at A.", "Visit B and C.", "Then D."])
        #expect(await store.walk(root: Self.root, for: .localPerson)?.cursor == 2)
    }

    @Test("a barge-in during step 2's narration pauses at step 1, and continue plays on from step 2")
    func bargeInPausesAtTheLastHeardStep() async {
        let (player, store, speaker, applied) = await Self.harness(cuts: [false, true])
        #expect(await player.play(root: Self.root, from: 0) == .paused(at: 0))
        let paused = await store.walk(root: Self.root, for: .localPerson)
        #expect(paused?.isPaused == true)
        #expect(paused?.pausedAt == 0, "the step being narrated when cut is not counted")
        #expect(paused?.cursor == 0)
        #expect(await applied.steps == [0, 1])

        #expect(await player.resume(root: Self.root) == .finished)
        #expect(await applied.steps == [0, 1, 1, 2], "continue resumes from the paused step, not the start")
        #expect(await speaker.said.suffix(2) == ["Visit B and C.", "Then D."])
        #expect(await store.walk(root: Self.root, for: .localPerson)?.isPaused == false)
    }

    @Test("start over plays from step 0, and a cut during step 0 leaves the walk paused before it")
    func startOverAndCutAtStepZero() async {
        let (player, store, speaker, applied) = await Self.harness(cuts: [])
        #expect(await player.play(root: Self.root, from: 0) == .finished)
        await speaker.setCuts([true])
        #expect(await player.play(root: Self.root, from: 0) == .paused(at: nil))
        #expect(await applied.steps.suffix(2) == [-1, 0], "start over resets the drawing, then step 0")
        let walk = await store.walk(root: Self.root, for: .localPerson)
        #expect(walk?.isPaused == true)
        #expect(walk?.cursor == nil, "paused before step 0")
        #expect(walk?.pausedAt == nil)
    }

    @Test("the first play does not reset; a step the board drifted from pauses before it, unsaid")
    func driftPausesWithoutNarration() async {
        let (player, store, speaker, applied) = await Self.harness(cuts: [])
        await applied.drift(1)
        #expect(await player.play(root: Self.root, from: 0) == .drifted(step: 1))
        #expect(await applied.steps == [0, 1], "no reset before a first play")
        #expect(await speaker.said == ["Start at A."], "the drifted step's narration is not said")
        let walk = await store.walk(root: Self.root, for: .localPerson)
        #expect(walk?.isPaused == true)
        #expect(walk?.pausedAt == 0)
    }

    @Test("a walk with no playback registered does not play")
    func noPlaybackNoWalk() async {
        let store = WalkStore()
        let player = WalkPlayer(store: store, speaker: ScriptedSpeaker())
        #expect(await player.play(root: Self.root, from: 0) == .noWalk)
    }
}

@Suite("A finished agent answer is written as one (VOI-230 C)")
struct AgentAnswerKindTests {

    @Test("the cache writer keeps the kind its caller names")
    func writerKeepsTheNamedKind() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent-answer-kind-\(UUID().uuidString)")
        let store = FactStore(directory: directory)
        let queue = DispatchQueue(label: "test.working-memory")
        let writer = WorkingMemoryCacheWriter(store: store, queue: queue, trace: { _ in })
        let boardID = UUID()
        writer.upsert(boardID: boardID, id: "answer-1", text: "Answered: six frames.", source: "lookup",
                      kind: .agentAnswer)
        queue.sync {}
        let entry = try #require(try store.load(boardID: boardID)?.cache.first { $0.id == "answer-1" })
        #expect(entry.kind == .agentAnswer)
    }
}
