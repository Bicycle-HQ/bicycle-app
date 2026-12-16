import Foundation

/// 16 kHz mono, `EchoReferenceAligner.hopSamples` at a time; `near` and `far` equal length. `far`
/// must be aligned to `near`: a misaligned reference damages the near end more than silence.
public protocol EchoCancelling: Sendable {
    func process(near: [Float], far: [Float]) -> [Float]
}

/// No-op rather than an optional so the audio path has one shape.
public struct PassthroughEchoCanceller: EchoCancelling {
    public init() {}
    public func process(near: [Float], far: [Float]) -> [Float] { near }
}

/// The reference is tapped at `scheduleBuffer`, ahead of the speaker, so it is held back by
/// `delaySeconds`. Starvation yields silence, since a stale reference would subtract from the
/// user's voice.
public struct EchoReferenceAligner: Sendable {

    public static let hopSamples = 256

    public static let sampleRate: Double = 16_000

    /// Measured `scheduleBuffer` → mic on built-in speakers, mostly the player's 480 ms runway. A
    /// wrong value leaves echo and damages the near end.
    public static let measuredOutputDelaySeconds: TimeInterval = 0.560

    public let delaySeconds: TimeInterval

    /// Public so `EchoReferenceBus` can rebuild the timeline when a player at another rate starts.
    public let farEndSampleRate: Double
    private let hop: Int
    private let delay: Int

    /// Primed with `delay` samples of silence; priming is how the delay is expressed.
    private var buffer: [Float]
    /// Carried across calls with `fractionalPosition` so the resampler phase stays continuous.
    private var pending: [Float] = []
    private var fractionalPosition: Double = 0
    private var priming: Int
    /// Excludes priming silence, so an idle conversation does not run the model on every hop.
    private var queuedFarEnd = 0

    public init(
        farEndSampleRate: Double = 24_000,
        delaySeconds: TimeInterval = EchoReferenceAligner.measuredOutputDelaySeconds,
        hopSamples: Int = EchoReferenceAligner.hopSamples
    ) {
        self.farEndSampleRate = farEndSampleRate
        self.delaySeconds = delaySeconds
        self.hop = hopSamples
        self.delay = Self.delaySamples(seconds: delaySeconds)
        self.buffer = Array(repeating: 0, count: self.delay)
        self.priming = self.delay
    }

    /// Rounds, since a half-sample bias drifts over a reply; clamps negatives from `AVAudioEngine` to zero.
    public static func delaySamples(
        seconds: TimeInterval,
        sampleRate: Double = EchoReferenceAligner.sampleRate
    ) -> Int {
        guard seconds > 0 else { return 0 }
        return Int((seconds * sampleRate).rounded())
    }

    public var availableHops: Int {
        buffer.count / hop
    }

    public var queuedFarEndSamples: Int { queuedFarEnd }

    public mutating func appendFarEnd(_ samples: [Float]) {
        guard !samples.isEmpty else { return }
        guard farEndSampleRate != Self.sampleRate else {
            buffer.append(contentsOf: samples)
            queuedFarEnd += samples.count
            return
        }
        // Linear interpolation is enough: the room response dwarfs its error. The last input sample is carried in `pending`.
        let step = farEndSampleRate / Self.sampleRate
        let work = pending + samples
        var position = fractionalPosition
        var out: [Float] = []
        out.reserveCapacity(Int(Double(work.count) / step) + 2)
        while position + 1 < Double(work.count) {
            let index = Int(position)
            let frac = Float(position - Double(index))
            let a = work[index], b = work[index + 1]
            out.append(a + (b - a) * frac)
            position += step
        }
        let consumed = min(Int(position), work.count)
        pending = Array(work[consumed...])
        fractionalPosition = position - Double(consumed)
        buffer.append(contentsOf: out)
        queuedFarEnd += out.count
    }

    /// Always `hopSamples` long; silence when not enough reply is queued.
    public mutating func nextHop() -> [Float] {
        guard buffer.count >= hop else { return Array(repeating: 0, count: hop) }
        let out = Array(buffer[0..<hop])
        buffer.removeFirst(hop)
        let fromPriming = Swift.min(priming, hop)
        priming -= fromPriming
        queuedFarEnd = Swift.max(0, queuedFarEnd - (hop - fromPriming))
        return out
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
        buffer.append(contentsOf: repeatElement(0, count: delay))
        priming = delay
        queuedFarEnd = 0
        pending.removeAll(keepingCapacity: true)
        fractionalPosition = 0
    }
}
