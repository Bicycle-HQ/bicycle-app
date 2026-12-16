import Foundation
import Testing

@testable import Perceive

/// The turn-holding policy, with the model replaced by numbers.
@Suite("Smart Turn hold")
struct SmartTurnHoldTests {

    private static let tuning = SmartTurnHold.Tuning(
        candidateSilence: 0.2, maximumSilence: 2.5, completenessThreshold: 0.5)

    /// The silent-room defect, one layer up. Nothing has been said, so there is no turn to end and the model
    /// must not be consulted at all — a consult per chunk in an empty room is ~30 ms of ONNX inference
    /// several times a second, forever.
    @Test func silenceBeforeAnySpeechNeverConsultsTheModel() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        for _ in 0..<50 {
            #expect(hold.step(isSpeech: false, elapsed: 0.1) == .quiet)
        }
    }

    /// A pause shorter than the candidate window is not a decision point.
    @Test func aShortPauseIsNotYetACandidate() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        #expect(hold.step(isSpeech: true, elapsed: 0.1) == .speech)

        #expect(hold.step(isSpeech: false, elapsed: 0.1) == .quiet)
        #expect(hold.step(isSpeech: false, elapsed: 0.05) == .quiet)
    }

    @Test func aCandidatePauseConsultsTheModel() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)

        #expect(hold.step(isSpeech: false, elapsed: 0.25) == .consultModel(silence: 0.25))
    }

    /// A high score ends the turn immediately — the ~625 ms saving against a flat 900 ms threshold, which is
    /// the entire upside on a finished sentence.
    @Test func aConfidentScoreEndsTheTurnWellBeforeTheFlatThreshold() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)

        let resolution = hold.resolve(score: 0.93)
        #expect(resolution == .endTurn(score: 0.93, silence: 0.25))

        guard case let .endTurn(_, silence) = resolution else {
            Issue.record("a confident score must end the turn")
            return
        }
        #expect(silence < 0.9)
    }

    /// *"Put it in the, um, [2200 ms] downloads folder"* — the case a flat 900 ms threshold splits into two turns.
    @Test func aFilledPauseIsHeldPastTheFlatThreshold() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)

        var heldFor: TimeInterval = 0
        var holds = 0
        // 2.2 s of pause in 100 ms chunks, the model saying "not finished".
        for _ in 0..<22 {
            switch hold.step(isSpeech: false, elapsed: 0.1) {
            case .consultModel:
                if case let .hold(_, silence, consecutive) = hold.resolve(score: 0.08) {
                    heldFor = silence
                    holds = consecutive
                } else {
                    Issue.record("a low score must hold the turn open")
                }
            case .ceiling:
                Issue.record("the ceiling fired before the pause ended")
            case .quiet, .speech:
                break
            }
        }

        #expect(heldFor > 0.9)          // past the flat threshold that split it
        #expect(holds > 1)              // and held repeatedly, not once
        #expect(hold.isHolding)
    }

    /// The speaker resuming ends the hold and resets the clock, so the turn continues as one.
    @Test func speechResumingEndsTheHold() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.3)
        _ = hold.resolve(score: 0.1)
        #expect(hold.isHolding)

        #expect(hold.step(isSpeech: true, elapsed: 0.1) == .speech)
        #expect(!hold.isHolding)
        #expect(hold.currentSilence == 0)
    }

    /// The ceiling overrides a model still saying "not yet".
    @Test func theCeilingOverridesAModelThatKeepsHolding() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)

        var sawCeiling = false
        for _ in 0..<40 {
            switch hold.step(isSpeech: false, elapsed: 0.1) {
            case .consultModel:
                _ = hold.resolve(score: 0.01)   // "never finished"
            case let .ceiling(silence):
                sawCeiling = true
                #expect(silence >= Self.tuning.maximumSilence)
            case .quiet, .speech:
                break
            }
            if sawCeiling { break }
        }
        #expect(sawCeiling)
    }

    /// An abstention and a throw are the same thing to a turn: no opinion, fall through to the silence rule.
    @Test func anAbstentionEndsTheTurnRatherThanHangingIt() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)

        #expect(hold.resolve(score: nil) == .endTurn(score: nil, silence: 0.25))
        #expect(!hold.isHolding)
    }

    /// A score exactly at the threshold ends the turn — the comparison is `>=`, matching `converse
    /// --smart-turn`, so the two report the same verdict for the same audio.
    @Test func theThresholdIsInclusive() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)

        #expect(hold.resolve(score: 0.5) == .endTurn(score: 0.5, silence: 0.25))
    }

    /// After a barge-in the next turn has to earn its onset again.
    @Test func rearmingRequiresANewOnset() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)

        hold.rearm()

        #expect(hold.step(isSpeech: false, elapsed: 1.0) == .quiet)
        #expect(hold.step(isSpeech: false, elapsed: 5.0) == .quiet)
    }

    // MARK: - Ending a turn closes it

    /// 1795ms silence, smartturn 0.87 — ending the turn 260ms silence, smartturn 0.77 — ending the turn 254ms
    /// silence, smartturn 0.65 — ending the turn 251ms silence, smartturn 0.67 — ending the turn 262ms
    /// silence, smartturn 0.32 — holding (1) 519ms silence, smartturn 0.54 — ending the turn
    @Test func aFinishedTurnDoesNotKeepConsultingTheSameSilence() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)
        #expect(hold.resolve(score: 0.87) == .endTurn(score: 0.87, silence: 0.25))

        // Same silence, no new speech: there is no turn left to end.
        for _ in 0..<10 {
            #expect(hold.step(isSpeech: false, elapsed: 0.26) == .quiet)
        }
    }

    /// The ceiling exit has to close the turn too, or a mispredicted utterance is punished twice: once by the
    /// ceiling, then again every 200 ms for as long as the room stays quiet.
    @Test func theCeilingAlsoClosesTheTurn() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        #expect(hold.step(isSpeech: false, elapsed: 2.6) == .ceiling(silence: 2.6))

        for _ in 0..<10 {
            #expect(hold.step(isSpeech: false, elapsed: 0.26) == .quiet)
        }
    }

    /// An abstention ends the turn, so it closes it as well — otherwise a model that is throwing (a bad
    /// session, a range-check failure) is re-invoked several times a second in a silent room, which is the
    /// silent-room defect with extra steps.
    @Test func anAbstentionAlsoClosesTheTurn() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)
        #expect(hold.resolve(score: nil) == .endTurn(score: nil, silence: 0.25))

        for _ in 0..<10 {
            #expect(hold.step(isSpeech: false, elapsed: 0.26) == .quiet)
        }
    }

    /// …and the next real turn still works: closing the turn must not wedge the type shut.
    @Test func speechAfterAnEndedTurnOpensTheNextOne() {
        var hold = SmartTurnHold(tuning: Self.tuning)
        _ = hold.step(isSpeech: true, elapsed: 0.1)
        _ = hold.step(isSpeech: false, elapsed: 0.25)
        _ = hold.resolve(score: 0.87)
        #expect(hold.step(isSpeech: false, elapsed: 0.26) == .quiet)

        #expect(hold.step(isSpeech: true, elapsed: 0.26) == .speech)
        #expect(hold.step(isSpeech: false, elapsed: 0.25) == .consultModel(silence: 0.25))
    }

    /// The ceiling is checked before the candidate test, so it still fires under a configuration that puts
    /// the two in the wrong order.
    @Test func theCeilingFiresEvenIfItIsBelowTheCandidateWindow() {
        var hold = SmartTurnHold(
            tuning: SmartTurnHold.Tuning(
                candidateSilence: 1.0, maximumSilence: 0.5, completenessThreshold: 0.5))
        _ = hold.step(isSpeech: true, elapsed: 0.1)

        #expect(hold.step(isSpeech: false, elapsed: 0.6) == .ceiling(silence: 0.6))
    }
}
