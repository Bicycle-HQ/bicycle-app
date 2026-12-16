import Foundation
import Testing
@testable import Base
@testable import Stage

// Replays only on a replay request; narration that waited for the floor is not said after a stop, and a stop
// cuts what was handed over; cues fire from the first played sample; a control on a paused walk plays one
// step.

/// A speaker with a floor and an audio start the test opens.
private actor FloorSpeaker: Speaker {
    private(set) var said: [String] = []
    private(set) var cancelled: [String] = []
    private(set) var waiting = 0
    private var floor: [CheckedContinuation<Void, Never>] = []
    private var audio: [CheckedContinuation<Void, Never>] = []

    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        return Self.heard(utterance, played: true)
    }

    func say(_ utterance: Utterance, as kind: SpeechKind, onPartStarted: (@Sendable (Int) -> Void)?,
             proceed: (@Sendable () async -> Bool)?) async -> Heard {
        waiting += 1
        await withCheckedContinuation { floor.append($0) }
        if let proceed, !(await proceed()) { return Self.heard(utterance, played: false) }
        said.append(utterance.text)
        await withCheckedContinuation { audio.append($0) }
        onPartStarted?(0)
        return Self.heard(utterance, played: true)
    }

    func cancelSpeech(owner: String) async { cancelled.append(owner) }

    func grantFloor() { floor.forEach { $0.resume() }; floor = [] }
    func startAudio() { audio.forEach { $0.resume() }; audio = [] }
    var audioWaiting: Int { audio.count }

    private static func heard(_ utterance: Utterance, played: Bool) -> Heard {
        played ? Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: .complete)])
            : Heard(playbacks: [], unreported: [utterance.text])
    }
}

/// Plays or cuts each utterance as scripted, at once.
private actor CutScript: Speaker {
    private var cuts: [Bool]
    private(set) var said: [String] = []
    init(_ cuts: [Bool]) { self.cuts = cuts }
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        let cut = cuts.isEmpty ? false : cuts.removeFirst()
        return Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: cut ? .cut : .complete)])
    }
}

private final class Fired: @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [Address] = []
    func append(_ address: Address) { lock.withLock { rows.append(address) } }
    var all: [Address] { lock.withLock { rows } }
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<100 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

@Suite("Walk fix round 2 (VOI-230 C)")
struct WalkFixRound2Tests {

    private static let root = Address(surface: "sketch", part: "bfs")
    private static let steps = (0..<3).map { Address(surface: "sketch", part: "bfs-s\($0)") }

    @Test("a drawing request that mentions again, against or go through is not a replay",
          arguments: ["draw the case for and against caching", "draw it again with a retry box",
                      "what happens when we go through checkout", "run it through the parser step by step"])
    func notAReplay(question: String) {
        let answer = WhiteboardProcessIntent().process(question: question)
        #expect(answer.startOver == false)
        #expect(answer.stepwise == false)
    }

    @Test("a request that is nothing but a replay is one",
          arguments: ["animate it", "Play it again.", "start over", "Can you run it again, please?"])
    func aReplay(question: String) {
        #expect(WhiteboardProcessIntent().process(question: question).startOver)
    }

    @Test("one step at a time is no step count")
    func oneStepAtATime() {
        #expect(WhiteboardProcessIntent.requestedSteps(in: "show it one step at a time") == nil)
        #expect(WhiteboardProcessIntent.requestedSteps(in: "in five steps") == 5)
    }

    @Test("a narration still waiting for the floor when the walk stops is never said, and the stop cuts it")
    func stopBeforeTheFloorIsGranted() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps, autoplay: true), for: .localPerson)
        let speaker = FloorSpeaker()
        let player = WalkPlayer(store: store, speaker: speaker)
        await player.register(root: Self.root, steps: Self.steps.map {
            WalkStepPlayback(address: $0, narration: "Step \($0.part!).", apply: { true })
        })
        let play = Task { await player.play(root: Self.root, from: 0) }
        #expect(await eventually { await speaker.waiting == 1 })
        await player.stop()
        await speaker.grantFloor()
        await speaker.startAudio()
        _ = await play.value
        #expect(await speaker.said.isEmpty)
        #expect(await speaker.cancelled == [WalkPlayer.speechOwner])
    }

    @Test("a narration's cue fires once its audio started, not when it was handed over")
    func cueWaitsForAudio() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: [Self.steps[0]]), for: .localPerson)
        let speaker = FloorSpeaker()
        let fired = Fired()
        let player = WalkPlayer(store: store, speaker: speaker, fireCue: { fired.append($0) },
                                charactersPerSecond: nil)
        await player.register(root: Self.root, steps: [
            WalkStepPlayback(address: Self.steps[0], narration: "⟨hl:queue⟩The queue.", apply: { true }),
        ])
        let play = Task { await player.play(root: Self.root, from: 0) }
        #expect(await eventually { await speaker.waiting == 1 })
        await speaker.grantFloor()
        #expect(await eventually { await speaker.audioWaiting == 1 })
        try? await Task.sleep(nanoseconds: 30_000_000)
        #expect(fired.all.isEmpty, "the floor was granted but no audio played yet")
        await speaker.startAudio()
        _ = await play.value
        #expect(await eventually { fired.all == [Address(surface: "sketch", part: "queue")] })
    }

    @Test("after a cut, next on the paused walk plays one step")
    func nextOnAPausedWalkPlaysOneStep() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps, autoplay: true), for: .localPerson)
        let speaker = CutScript([false, true])
        let player = WalkPlayer(store: store, speaker: speaker)
        await player.register(root: Self.root, steps: Self.steps.indices.map { index in
            WalkStepPlayback(address: Self.steps[index], narration: "Step \(index).", apply: { true })
        })
        #expect(await player.play(root: Self.root, from: 0) == .paused(at: 0))
        let staging = AppPlanStaging(walks: store, player: player, show: { _ in true })
        let plan = Decide.TurnPlan(intent: .control(.next, root: Self.root), pieces: [], placement: .none,
                                   voiceBudget: .short, source: .final, version: 1, actor: .localPerson)
        #expect(await staging.stage(plan) == [.show(Self.steps[1])])
        #expect(await eventually { await speaker.said.count >= 3 })
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(await speaker.said == ["Step 0.", "Step 1.", "Step 1."], "one step, not on to the end")
    }
}
