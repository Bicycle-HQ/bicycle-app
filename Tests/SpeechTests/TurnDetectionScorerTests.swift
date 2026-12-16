import Foundation
import Testing
@testable import Perceive

/// TC1 / Gate A's arithmetic, tested here because it cannot be tested where it runs: `VoiceCheck` is an
/// executableTarget and an executableTarget cannot be imported by a test target.

@Test("an extra observed end beyond what was expected counts as a false end")
func extraObservedEndIsAFalseEnd() {
    // Clip expected one turn-end; the detector reported two — one false end. speechEndMs is below both
    // observations, so neither is also an early end.
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 700, observedLatenciesMs: [820, 1440])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.falseEnds == 1)
    #expect(summary.missedEnds == 0)
}

@Test("no observed end where one was expected counts as a missed end")
func noObservedEndIsAMissedEnd() {
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 900, observedLatenciesMs: [])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.missedEnds == 1)
    #expect(summary.falseEnds == 0)
}

@Test("an exact match produces neither a false end nor a missed end")
func exactMatchProducesNoErrors() {
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 900, observedLatenciesMs: [960])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.falseEnds == 0)
    #expect(summary.missedEnds == 0)
}

@Test("false ends and missed ends accumulate across clips independently")
func errorsAccumulateAcrossClips() {
    let clips = [
        // two turn-ends beyond the one expected: +2 false ends
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 400, observedLatenciesMs: [500, 900, 1300]),
        // none observed where one was expected: +1 missed end
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 900, observedLatenciesMs: []),
        // exact match: contributes neither
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 650, observedLatenciesMs: [700]),
    ]
    let summary = TurnDetectionScorer.score(clips)
    #expect(summary.falseEnds == 2)
    #expect(summary.missedEnds == 1)
}

@Test("median of an even-sized sample averages the two middle values")
func medianOfEvenSampleAverages() {
    // Pooled latencies across clips, sorted: 100, 200, 300, 400 -> (200+300)/2 = 250
    let clips = [
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 50, observedLatenciesMs: [400, 100]),
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 50, observedLatenciesMs: [300, 200]),
    ]
    let summary = TurnDetectionScorer.score(clips)
    #expect(summary.medianLatencyMs == 250)
}

@Test("median of an odd-sized sample is the middle value")
func medianOfOddSampleIsMiddle() {
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 3, speechEndMs: 50, observedLatenciesMs: [500, 100, 900])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.medianLatencyMs == 500)
}

@Test("a genuine 0ms detection reports a real 0 median, not nil")
func genuineZeroMedianIsDistinctFromNoMedian() {
    // An end observed at the very first millisecond is a real (if unrealistic) measurement -- 0 is the
    // correct value here, and must be distinguishable from the empty-sample case below, which reports nil.
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 0, observedLatenciesMs: [0])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.medianLatencyMs == 0)
    #expect(summary.medianLatencyMs != nil)
}

@Test("an empty set of clips reports zero counts and no median rather than trapping")
func emptyClipSetReportsZeros() {
    let summary = TurnDetectionScorer.score([])
    #expect(summary.falseEnds == 0)
    #expect(summary.missedEnds == 0)
    #expect(summary.earlyEnds == 0)
    // nil, not 0 -- no turn-end was ever observed, so there is no median latency to report.
    #expect(summary.medianLatencyMs == nil)
}

@Test("a clip expecting zero ends with none observed contributes no latency and no errors")
func noExpectedNoObservedIsClean() {
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 0, speechEndMs: 0, observedLatenciesMs: [])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.falseEnds == 0)
    #expect(summary.missedEnds == 0)
    #expect(summary.earlyEnds == 0)
    #expect(summary.medianLatencyMs == nil)
}

// MARK: - Early ends (Finding 2)
// `falseEnds` degenerates for tier 1: `StreamingEouAsrManager` confirms EOU at most once per session, and
// every TC1 fixture expects exactly one end, so `observed` never exceeds `expectedTurnEnds` and `falseEnds`
// is structurally 0 no matter how badly tier 1 mistimes its one shot.

@Test("an end that fires well before speech finished counts as an early end")
func earlyEndWellBeforeSpeechFinishes() {
    // Speech genuinely ends at 4000ms (e.g. after a mid-clause filled pause); the detector fired during that
    // pause, at 1200ms.
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 4000, observedLatenciesMs: [1200])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.earlyEnds == 1)
}

@Test("an end that fires just after speech finished is not an early end")
func endJustAfterSpeechFinishesIsNotEarly() {
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 4000, observedLatenciesMs: [4300])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.earlyEnds == 0)
}

@Test("an end that fires exactly at the speech-end boundary is not an early end")
func endAtBoundaryIsNotEarly() {
    // Firing AT the moment speech ends is not premature — only strictly BEFORE counts, matching "landing
    // meaningfully before speech finished".
    let clip = TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 4000, observedLatenciesMs: [4000])
    let summary = TurnDetectionScorer.score([clip])
    #expect(summary.earlyEnds == 0)
}

@Test("early ends accumulate across clips and are independent of the false/missed buckets")
func earlyEndsAccumulateIndependently() {
    let clips = [
        // one early end, exact count match (no false/missed contribution)
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 4000, observedLatenciesMs: [1200]),
        // two early ends, both beyond the one expected (also 1 false end)
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 5000, observedLatenciesMs: [1000, 2000]),
        // an on-time end contributes nothing to earlyEnds
        TurnDetectionScorer.ClipResult(expectedTurnEnds: 1, speechEndMs: 900, observedLatenciesMs: [950]),
    ]
    let summary = TurnDetectionScorer.score(clips)
    #expect(summary.earlyEnds == 3)
    #expect(summary.falseEnds == 1)
}
