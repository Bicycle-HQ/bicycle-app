import Foundation
import Testing
@testable import Base
@testable import Stage

// A show is claimed only once its step applied; two plays of one walk do not clobber each other; a stop while
// a step is being applied never speaks that step.

/// Holds each `say` until the test releases it, then plays or cuts it.
private actor GatedSpeaker: Speaker {
    private(set) var said: [String] = []
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        let cut = await withCheckedContinuation { waiting.append($0) }
        return Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text),
            outcome: cut ? .cut : .complete)])
    }

    var pending: Int { waiting.count }

    func release(cut: Bool) {
        guard !waiting.isEmpty else { return }
        waiting.removeFirst().resume(returning: cut)
    }
}

/// Plays every utterance in full at once.
private actor InstantSpeaker: Speaker {
    private(set) var said: [String] = []
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard {
        said.append(utterance.text)
        return Heard(playbacks: [UtterancePlayback(
            tag: UtteranceTag(id: 0, owner: utterance.owner, text: utterance.text), outcome: .complete)])
    }
}

/// An apply that waits until the test opens it.
private actor Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var entered = 0
    func wait() async {
        entered += 1
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { waiters.forEach { $0.resume() }; waiters = [] }
}

private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return await condition()
}

@Suite("Walk player fix round (VOI-230 C)")
struct WalkPlayerFixRoundTests {

    private static let root = Address(surface: "sketch", part: "bfs")
    private static let steps = (0..<3).map { Address(surface: "sketch", part: "bfs-s\($0)") }

    @Test("an autoplay control whose first step does not apply claims no show")
    func autoplayClaimsNothingUntilApplied() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps, cursor: 0, autoplay: true), for: .localPerson)
        let player = WalkPlayer(store: store, speaker: GatedSpeaker())
        await player.register(root: Self.root, steps: Self.steps.map {
            WalkStepPlayback(address: $0, narration: "", apply: { false })
        })
        let staging = AppPlanStaging(walks: store, player: player, show: { _ in true })
        let plan = Decide.TurnPlan(intent: .control(.next, root: Self.root), pieces: [], placement: .none,
                                   voiceBudget: .short, source: .final, version: 1, actor: .localPerson)
        #expect(await staging.stage(plan) == [], "the step did not apply, so nothing was shown")
    }

    @Test("a newer play's walk is not clobbered when the older play's narration ends")
    func stalePlayLeavesTheStoreAlone() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps, autoplay: true), for: .localPerson)
        let speaker = GatedSpeaker()
        let player = WalkPlayer(store: store, speaker: speaker)
        await player.register(root: Self.root, steps: Self.steps.map {
            WalkStepPlayback(address: $0, narration: "Step \($0.part!).", apply: { true })
        })
        let first = Task { await player.play(root: Self.root, from: 0) }
        #expect(await eventually { await speaker.pending == 1 })
        await player.stop()
        let second = Task { await player.play(root: Self.root, from: 2) }
        #expect(await eventually { await speaker.pending == 2 })
        // The newer play's step plays in full; then the older one's is cut.
        await speaker.release(cut: true)
        await speaker.release(cut: false)
        _ = await first.value
        #expect(await second.value == .finished)
        let walk = await store.walk(root: Self.root, for: .localPerson)
        #expect(walk?.isPaused == false, "the older play's cut does not pause the newer play's walk")
        #expect(walk?.cursor == 2)
    }

    @Test("a stop while a step is being applied never speaks that step")
    func stopDuringApplyIsSilent() async {
        let store = WalkStore()
        await store.push(Walk(root: Self.root, steps: Self.steps, autoplay: true), for: .localPerson)
        let speaker = InstantSpeaker()
        let gate = Gate()
        let player = WalkPlayer(store: store, speaker: speaker)
        await player.register(root: Self.root, steps: Self.steps.map {
            WalkStepPlayback(address: $0, narration: "Step \($0.part!).", apply: { await gate.wait(); return true })
        })
        let play = Task { await player.play(root: Self.root, from: 0) }
        #expect(await eventually { await gate.entered == 1 })
        await player.stop()
        await gate.open()
        _ = await play.value
        #expect(await speaker.said.isEmpty)
    }
}
