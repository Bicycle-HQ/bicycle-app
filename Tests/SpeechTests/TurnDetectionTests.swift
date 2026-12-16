import Foundation
import Testing
@testable import Base
@testable import Perceive
@testable import Stage

/// A VAD stub that always reports the trailing window as silence, regardless of duration.
struct AlwaysSilentVAD: SilenceProposing {
    func isSilent(_ trailing: TrailingAudio) -> Bool { true }
}

/// A `TurnConfirming` that replays a fixed script of answers, one per call.
final class ScriptedConfirmer: TurnConfirming, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool?]

    init(answers: [Bool?]) {
        self.answers = answers
    }

    // Locking lives in a synchronous helper: NSLock's lock/unlock are marked unavailable from asynchronous
    // contexts, so the blocking part has to happen off the async call site, not inside it.
    private func nextAnswer() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        guard !answers.isEmpty else { return nil }
        return answers.removeFirst()
    }

    func speakerHasFinished(_ audio: CapturedAudio) async -> Bool? {
        nextAnswer()
    }
}

/// A `TurnConfirming` that records the audio it was handed.
final class RecordingConfirmer: TurnConfirming, @unchecked Sendable {
    let received = Collected<CapturedAudio>()

    func speakerHasFinished(_ audio: CapturedAudio) async -> Bool? {
        received.append(audio)
        return true
    }
}

@Test("the confirmer is handed the pulled trailing window, not an empty buffer")
func confirmerReceivesThePulledTrailingWindow() async {
    let expectedAudio = CapturedAudio(samples: [0.1, 0.2, 0.3, 0.4], sampleRate: 16_000)
    let confirmer = RecordingConfirmer()
    let detector = TieredTurnDetector(
        vad: AlwaysSilentVAD(), confirmer: confirmer, tier: .two,
        trailingWindow: { expectedAudio }
    )

    // A candidate is what triggers the pull — the provider must not be called on ticks that never reach the
    // confirmer.
    _ = await detector.candidateReached(trailing: .silence(1.0))

    #expect(confirmer.received.values == [expectedAudio])
}

@Test("a candidate the confirmer rejects does not end the turn")
func rejectedCandidateKeepsListening() async {
    let confirmer = ScriptedConfirmer(answers: [false, true])
    let detector = TieredTurnDetector(vad: AlwaysSilentVAD(), confirmer: confirmer, tier: .two)

    // "so the thing is… uh…" — the pause is real, the turn is not over.
    #expect(await detector.candidateReached(trailing: .silence(1.0)) == false)
    #expect(await detector.candidateReached(trailing: .silence(1.0)) == true)
}

@Test("a confirmer with no opinion falls through to the silence rule, not to yes")
func abstentionFallsThroughToTierThree() async {
    // Unsupported language, or Smart Turn not installed.
    let detector = TieredTurnDetector(vad: AlwaysSilentVAD(),
                                      confirmer: ScriptedConfirmer(answers: [nil]),
                                      tier: .two)
    #expect(await detector.candidateReached(trailing: .silence(0.4)) == false)
    #expect(await detector.candidateReached(trailing: .silence(1.4)) == true)
}

@Test("a confirmer that never says finished still ends the turn at the ceiling")
func maximumSilenceOverridesTheConfirmer() async {
    // The failure this prevents: the model mispredicts on one utterance and the loop waits forever.
    let never = ScriptedConfirmer(answers: Array(repeating: false, count: 100))
    let detector = TieredTurnDetector(
        vad: AlwaysSilentVAD(), confirmer: never, tier: .two,
        tuning: TurnDetectionTuning(candidateSilence: 0.2, maximumSilence: 2.5)
    )

    #expect(await detector.candidateReached(trailing: .silence(2.4)) == false)
    #expect(await detector.candidateReached(trailing: .silence(2.6)) == true)
    // And it says which rule fired, so a conversation that feels sluggish can be diagnosed from the trace
    // rather than by guessing.
    #expect(detector.lastDecisionReason == "maximum silence reached")
}

@Test("the tier degrades to three, and says so, when the confirmer is absent")
func absentConfirmerDegradesAudibly() async {
    let detector = TieredTurnDetector(vad: AlwaysSilentVAD(), confirmer: nil, tier: .two)
    #expect(detector.effectiveTier == .three)
    // Named, not merely lower.
    #expect(detector.degradationReason == "Smart Turn is not installed")
}

// MARK: - BargeInGate (Task C3 — cutting the agent off)

/// They are written out chunk by chunk rather than summarised so that a later reader changing the threshold
/// sees exactly which real recording each expectation stands for.

@Test("the barge-in gate opens on 08-barge-in's measured three-chunk run")
func bargeInGateOpensOnTheBargeInFixture() {
    // `08-barge-in` is literally the utterance "no wait" (628ms) and reads `111000…` — three above-threshold
    // 256ms chunks and then nothing.
    var gate = BargeInGate()
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .bargeIn)
}

@Test("the barge-in gate rejects 10-noise-then-silence's measured two-chunk run")
func bargeInGateRejectsTheNoiseFixture() {
    // `10-noise-then-silence` ("um" plus room noise) reads `11000…` — the fixture set's only negative, and
    // the reason this gate is not the listening-side one.
    var gate = BargeInGate()
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: false) == .quiet)
    // …and the rest of the clip is silence.
    for _ in 0..<20 {
        #expect(gate.admit(isAboveThreshold: false) == .quiet)
    }
}

@Test("silence re-arms the run rather than pausing it")
func bargeInGateRunDoesNotSpanSilence() {
    // Without this, two coughs a second apart would combine into a barge-in that neither of them earned.
    var gate = BargeInGate()
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: false) == .quiet)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(isAboveThreshold: true) == .bargeIn)
}

@Test("the shipped requirement is the only one that admits \"no wait\" and rejects the noise clip")
func bargeInGateRequirementIsTheOnlyValueThatWorks() {
    // The whole measurement, in one test.
    func fires(_ pattern: [Bool], requiring chunks: Int) -> Bool {
        var gate = BargeInGate(requiredRunChunks: chunks)
        return pattern.contains { gate.admit(isAboveThreshold: $0) == .bargeIn }
    }
    let bargeInFixture = [true, true, true] + Array(repeating: false, count: 12)   // 08-barge-in
    let noiseFixture = [true, true] + Array(repeating: false, count: 12)           // 10-noise-then-silence

    #expect(fires(noiseFixture, requiring: 2), "2 admits the noise clip — a cough would cut the agent off")
    #expect(!fires(bargeInFixture, requiring: 4), "4 drops \"no wait\" — the fixture barge-in is named after")
    #expect(fires(bargeInFixture, requiring: BargeInGate.measuredRequiredRunChunks))
    #expect(!fires(noiseFixture, requiring: BargeInGate.measuredRequiredRunChunks))
}

@Test("an arbitrary one-word partial does not interrupt")
func bargeInGateRequiresTwoWordsForOrdinarySpeech() {
    var gate = BargeInGate()
    #expect(gate.admit(partial: "  ") == .ignored, "whitespace is the model having nothing decoded yet")
    #expect(gate.admit(partial: "hello") == .ignored)
    #expect(gate.admit(partial: "hello canvas") == .bargeIn)
}

@Test("a recognized one-word control interrupts immediately")
func bargeInGateAcceptsSingleWordControls() {
    for command in ["stop", "WAIT!", "no", "cancel", "pause", "hold", "enough", "yes"] {
        var gate = BargeInGate()
        #expect(gate.admit(partial: command) == .bargeIn, "\(command) should be an intentional barge-in")
    }
}

@Test("an empty partial does not cancel a run the VAD is building")
func bargeInGateEmptyPartialDoesNotResetTheRun() {
    // The two signals arrive on independent paths at independent rates.
    var gate = BargeInGate()
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(partial: "") == .ignored)
    #expect(gate.admit(isAboveThreshold: true) == .candidate)
    #expect(gate.admit(partial: "") == .ignored)
    #expect(gate.admit(isAboveThreshold: true) == .bargeIn)
}

@Test("the gate latches once it has fired, until it is re-armed")
func bargeInGateFiresOncePerReset() {
    var gate = BargeInGate()
    #expect(gate.admit(partial: "no wait") == .bargeIn)
    #expect(gate.admit(partial: "no wait i meant") == .ignored)
    for _ in 0..<10 { #expect(gate.admit(isAboveThreshold: true) == .ignored) }
    gate.reset()
    #expect(gate.admit(partial: "now listen") == .bargeIn)
}

// MARK: - SpeechOnsetGate (the front gate)

@Test("the shipped gate opens a turn on a single chunk of speech")
func onsetGateOpensOnOneChunkOfSpeech() {
    // "no" at a curt speaking rate is ~200ms of audio and crosses the VAD threshold for exactly ONE 256ms chunk.
    var gate = SpeechOnsetGate()
    #expect(gate.isOpen == false)
    #expect(gate.admit(isAboveThreshold: true) == true)
    #expect(gate.isOpen == true)
}

@Test("a closed gate never lets silence open a turn")
func onsetGateStaysClosedOnSilence() {
    // Without this the endpointer is consulted in a quiet room and fires a turn end — an ASR call on silence
    // — roughly once a second forever, because nothing in `TieredTurnDetector` requires that speech ever
    // happened.
    var gate = SpeechOnsetGate()
    for _ in 0..<50 {
        #expect(gate.admit(isAboveThreshold: false) == false)
    }
    #expect(gate.isOpen == false)
}

@Test("an open gate stays open through silence, and reset closes it again")
func onsetGateStaysOpenUntilReset() {
    // Trailing silence is exactly what the endpointer is measuring, so the gate must not re-close under it mid-turn.
    var gate = SpeechOnsetGate()
    gate.admit(isAboveThreshold: true)
    for _ in 0..<10 {
        #expect(gate.admit(isAboveThreshold: false) == true)
    }
    gate.reset()
    #expect(gate.isOpen == false)
    #expect(gate.admit(isAboveThreshold: false) == false)
}

@Test("a run requirement above one silently discards a short real utterance")
func onsetGateRunRequirementDropsShortUtterances() {
    var strict = SpeechOnsetGate(requiredRunChunks: 3)
    #expect(strict.admit(isAboveThreshold: true) == false)
    #expect(strict.admit(isAboveThreshold: true) == false)
    // The turn never opened at all.
    #expect(strict.admit(isAboveThreshold: false) == false)
    #expect(strict.isOpen == false)

    // The same gate opens for a three-chunk utterance, so the difference really is utterance LENGTH — which
    // is why no value above 1 can tell a short word from a transient at 256ms granularity.
    var again = SpeechOnsetGate(requiredRunChunks: 3)
    #expect(again.admit(isAboveThreshold: true) == false)
    #expect(again.admit(isAboveThreshold: true) == false)
    #expect(again.admit(isAboveThreshold: true) == true)

    // And the shipped value is the one that cannot do that.
    #expect(SpeechOnsetGate.measuredRequiredRunChunks == 1)
}

@Test("a run requirement counts CONSECUTIVE chunks, not chunks in total")
func onsetGateRunMustBeConsecutive() {
    // A debounce that accumulated non-adjacent chunks would be a loudness counter, not a transient rejecter:
    // two door slams a minute apart would open a turn.
    var gate = SpeechOnsetGate(requiredRunChunks: 3)
    #expect(gate.admit(isAboveThreshold: true) == false)
    #expect(gate.admit(isAboveThreshold: false) == false)
    #expect(gate.admit(isAboveThreshold: true) == false)
    #expect(gate.admit(isAboveThreshold: true) == false)
    #expect(gate.admit(isAboveThreshold: true) == true)
}
