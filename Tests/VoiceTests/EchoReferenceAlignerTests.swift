import Testing
import Foundation
@testable import Perceive

/// The canceller can only subtract the reply from the microphone if the reference it is handed is the same
/// audio the room heard, at the same rate, at the same instant.
@Suite("EchoReferenceAligner")
struct EchoReferenceAlignerTests {

    // MARK: the delay arithmetic

    @Test("a delay in seconds becomes a whole number of 16 kHz samples")
    func delayArithmetic() {
        #expect(EchoReferenceAligner.delaySamples(seconds: 0) == 0)
        #expect(EchoReferenceAligner.delaySamples(seconds: 0.016) == 256)
        #expect(EchoReferenceAligner.delaySamples(seconds: 0.5) == 8_000)
        // Rounds rather than truncates: half a sample of bias, applied to every hop for the length of a
        // reply, is a drift and not a rounding.
        #expect(EchoReferenceAligner.delaySamples(seconds: 0.0000625) == 1)
        // Negative delay is not representable — the reference cannot lead the microphone — and is clamped
        // rather than trapped, because the number arrives from `AVAudioEngine` at runtime.
        #expect(EchoReferenceAligner.delaySamples(seconds: -1) == 0)
    }

    @Test("the hop is 256 samples of 16 kHz mono, the rate LocalVQE works in")
    func hopShape() {
        #expect(EchoReferenceAligner.hopSamples == 256)
        #expect(EchoReferenceAligner.sampleRate == 16_000)
    }

    // MARK: the delay line

    @Test("with no far end pushed, every hop is silence")
    func silenceWhenNothingIsPlaying() {
        var aligner = EchoReferenceAligner(delaySeconds: 0)
        let hop = aligner.nextHop()
        #expect(hop.count == 256)
        #expect(hop.allSatisfy { $0 == 0 })
    }

    @Test("a zero delay hands back the far end as soon as it arrives")
    func zeroDelayPassesThrough() {
        // 24 kHz in, so 384 far-end samples make one 256-sample 16 kHz hop.
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0)
        aligner.appendFarEnd(Array(repeating: 1, count: 256))
        let hop = aligner.nextHop()
        #expect(hop.count == 256)
        // The interpolator's first sample starts from a zeroed history, so the leading sample may ramp;
        // everything after it is the far end.
        #expect(hop.dropFirst().allSatisfy { $0 > 0.99 })
    }

    @Test("the delay holds the reference back by exactly that many samples")
    func delayHoldsTheReferenceBack() {
        // One hop of delay: the first hop out must be silence, and the far end must appear on the second.
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0.016)
        aligner.appendFarEnd(Array(repeating: 1, count: 512))
        let first = aligner.nextHop()
        let second = aligner.nextHop()
        #expect(first.allSatisfy { $0 == 0 })
        #expect(second.dropFirst().allSatisfy { $0 > 0.99 })
    }

    @Test("running out of far end yields silence rather than stale audio")
    func starvationIsSilence() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0)
        aligner.appendFarEnd(Array(repeating: 1, count: 256))
        _ = aligner.nextHop()
        // The reply ended.
        #expect(aligner.nextHop().allSatisfy { $0 == 0 })
    }

    @Test("a reset drops the reply that was in flight")
    func resetClears() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0)
        aligner.appendFarEnd(Array(repeating: 1, count: 1024))
        aligner.reset()
        #expect(aligner.nextHop().allSatisfy { $0 == 0 })
    }

    // MARK: the resampling

    @Test("24 kHz far end becomes 16 kHz at two samples out for every three in")
    func resampleRatio() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 24_000, delaySeconds: 0)
        // 3 hops' worth: 768 output samples needs 1152 input samples.
        aligner.appendFarEnd(Array(repeating: 0.5, count: 1_152))
        var produced = 0
        for _ in 0..<3 where aligner.availableHops > 0 {
            produced += aligner.nextHop().count
        }
        #expect(produced == 768)
    }

    @Test("a 1 kHz tone resampled 24 → 16 kHz is still a 1 kHz tone")
    func resampleTone() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 24_000, delaySeconds: 0)
        let inRate = 24_000.0, outRate = 16_000.0, freq = 1_000.0
        let input = (0..<7_200).map { Float(sin(2 * .pi * freq * Double($0) / inRate)) }
        aligner.appendFarEnd(input)

        var output: [Float] = []
        while aligner.availableHops > 0 { output += aligner.nextHop() }
        #expect(output.count >= 4_600)

        // Correlate against the tone the resampler should have produced, skipping the first hop (the
        // interpolator's zeroed history).
        let expected = (0..<output.count).map { Float(sin(2 * .pi * freq * Double($0) / outRate)) }
        let a = Array(output.dropFirst(256)), b = Array(expected.dropFirst(256))
        var dot: Double = 0, na: Double = 0, nb: Double = 0
        for i in 0..<a.count {
            dot += Double(a[i]) * Double(b[i]); na += Double(a[i] * a[i]); nb += Double(b[i] * b[i])
        }
        let correlation = dot / (na.squareRoot() * nb.squareRoot())
        // Linear interpolation at a 1.5× decimation is not perfect — it rolls off the top of the band — but
        // at 1 kHz against 8 kHz of headroom it is very nearly exact, and 0.99 catches a phase or ratio error
        // while tolerating the interpolator's real, small, error.
        #expect(correlation > 0.99, "correlation was \(correlation)")
    }

    @Test("the resampler carries its phase across calls rather than restarting")
    func resamplePhaseIsContinuous() {
        // 24 → 16 kHz consumes 1.5 input samples per output sample, so a 385-sample push leaves half a sample
        // of remainder.
        var chunked = EchoReferenceAligner(farEndSampleRate: 24_000, delaySeconds: 0)
        var whole = EchoReferenceAligner(farEndSampleRate: 24_000, delaySeconds: 0)
        let tone = (0..<3_845).map { Float(sin(2 * .pi * 700 * Double($0) / 24_000)) }
        for chunk in stride(from: 0, to: tone.count, by: 385) {
            chunked.appendFarEnd(Array(tone[chunk..<min(chunk + 385, tone.count)]))
        }
        whole.appendFarEnd(tone)

        var a: [Float] = [], b: [Float] = []
        while chunked.availableHops > 0 { a += chunked.nextHop() }
        while whole.availableHops > 0 { b += whole.nextHop() }
        #expect(a.count == b.count)
        for i in 0..<min(a.count, b.count) {
            #expect(abs(a[i] - b[i]) < 1e-5, "sample \(i) diverged: \(a[i]) vs \(b[i])")
        }
    }

    // MARK: the default

    @Test("the default delay is the measured one and is overridable")
    func measuredDefault() {
        // The test pins that the default is wired through, not the value itself, which the owner's runs move.
        #expect(EchoReferenceAligner.measuredOutputDelaySeconds > 0)
        let aligner = EchoReferenceAligner()
        #expect(aligner.delaySeconds == EchoReferenceAligner.measuredOutputDelaySeconds)
        #expect(EchoReferenceAligner(delaySeconds: 0.25).delaySeconds == 0.25)
    }
}

/// The seam itself.
@Suite("EchoCancelling")
struct EchoCancellingSeamTests {

    /// Subtracts the reference outright — not a real canceller, but it has the exact shape of one, and a
    /// perfect canceller on a perfect echo is the clearest statement of what the seam promises.
    struct PerfectCanceller: EchoCancelling {
        func process(near: [Float], far: [Float]) -> [Float] {
            zip(near, far).map { $0 - $1 }
        }
    }

    @Test("a canceller handed the exact echo returns the near end alone")
    func perfectCancellation() {
        let near = (0..<256).map { Float(sin(Double($0) / 8)) }
        let far = (0..<256).map { Float(0.4 * cos(Double($0) / 5)) }
        let mic = zip(near, far).map(+)
        let out = PerfectCanceller().process(near: mic, far: far)
        for i in 0..<256 { #expect(abs(out[i] - near[i]) < 1e-6) }
    }

    @Test("a pass-through canceller is the identity, which is what `apple` means")
    func passThrough() {
        let near = (0..<256).map { Float($0) / 256 }
        #expect(PassthroughEchoCanceller().process(near: near, far: Array(repeating: 1, count: 256)) == near)
    }
}

/// The delay line's own priming silence is not a reply.
@Suite("EchoReferenceAlignerQueue")
struct EchoReferenceAlignerQueueTests {

    @Test("a primed but unfed aligner has no far end queued")
    func primingIsNotAReply() {
        let aligner = EchoReferenceAligner(delaySeconds: 0.560)
        #expect(aligner.availableHops > 0, "the priming is there")
        #expect(aligner.queuedFarEndSamples == 0, "but it is not a reply")
    }

    @Test("published far end is counted, and drains as it is read")
    func queueDrains() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0.016)
        aligner.appendFarEnd(Array(repeating: 1, count: 512))
        #expect(aligner.queuedFarEndSamples == 512)
        _ = aligner.nextHop()   // all priming
        #expect(aligner.queuedFarEndSamples == 512)
        _ = aligner.nextHop()
        #expect(aligner.queuedFarEndSamples == 256)
        _ = aligner.nextHop()
        #expect(aligner.queuedFarEndSamples == 0)
    }

    @Test("a reset empties the queue as well as the buffer")
    func resetEmptiesQueue() {
        var aligner = EchoReferenceAligner(farEndSampleRate: 16_000, delaySeconds: 0.016)
        aligner.appendFarEnd(Array(repeating: 1, count: 512))
        aligner.reset()
        #expect(aligner.queuedFarEndSamples == 0)
    }
}
