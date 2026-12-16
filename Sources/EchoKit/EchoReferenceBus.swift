import Foundation
import Base
import Runtime
import Perceive

/// Shares the far-end reference between the TTS render thread and the mic IO thread.
/// `NSLock`, not an actor: both callers are realtime and cannot await. No guessed device delay is added;
/// LocalVQE estimates the delay itself.
public final class EchoReferenceBus: @unchecked Sendable {

    private let lock = NSLock()
    private var aligner: EchoReferenceAligner

    /// Tells a late reference (hold the mic chunk) from no reply (process against silence).
    private var replyIsPlaying = false

    public init(aligner: EchoReferenceAligner = EchoReferenceAligner(
        farEndSampleRate: 24_000, delaySeconds: 0
    )) {
        self.aligner = aligner
    }

    public func configure(aligner: EchoReferenceAligner) {
        lock.lock()
        self.aligner = aligner
        lock.unlock()
    }

    /// A different `sampleRate` rebuilds the timeline; publishing players never overlap.
    public func publishFarEnd(_ samples: [Float], sampleRate: Double? = nil, gain: Float = 1) {
        lock.lock()
        if let sampleRate, sampleRate > 0, sampleRate != aligner.farEndSampleRate {
            aligner = EchoReferenceAligner(
                farEndSampleRate: sampleRate, delaySeconds: aligner.delaySeconds
            )
        }
        replyIsPlaying = true
        aligner.appendFarEnd(gain == 1 ? samples : samples.map { $0 * gain })
        lock.unlock()
    }

    /// Keeps the rendered tail: the mic can still hear room echo after the last buffer plays.
    public func replyEnded() {
        lock.lock()
        replyIsPlaying = false
        lock.unlock()
    }

    /// Discards the queued reference so it is not subtracted from the person who interrupted.
    public func replyInterrupted() {
        lock.lock()
        replyIsPlaying = false
        aligner.reset()
        lock.unlock()
    }

    public var isReplyInFlight: Bool {
        lock.lock()
        defer { lock.unlock() }
        return replyIsPlaying || aligner.queuedFarEndSamples > 0
    }

    public var availableReferenceSamples: Int {
        lock.lock()
        defer { lock.unlock() }
        return aligner.availableHops * EchoReferenceAligner.hopSamples
    }

    /// `nil` until a complete reference is queued: LocalVQE must not learn from a silence-padded partial frame.
    public func takeReference(hops: Int) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        guard replyIsPlaying || aligner.queuedFarEndSamples > 0 else { return nil }
        guard aligner.availableHops >= hops else { return nil }
        var out: [Float] = []
        out.reserveCapacity(hops * EchoReferenceAligner.hopSamples)
        for _ in 0..<hops { out += aligner.nextHop() }
        return out
    }

    /// Silence when nothing plays, so LocalVQE keeps its state across gaps. A short reference while
    /// playing returns `nil` if `holdForLateReference`, else is padded so the timeline does not fall behind.
    public func takeReferenceOrSilence(
        hops: Int, holdForLateReference: Bool
    ) -> (samples: [Float], referenceHops: Int)? {
        let hopSamples = EchoReferenceAligner.hopSamples
        lock.lock()
        defer { lock.unlock() }
        let hasRendered = aligner.queuedFarEndSamples > 0
        guard replyIsPlaying || hasRendered else {
            return ([Float](repeating: 0, count: hops * hopSamples), 0)
        }
        let available = aligner.availableHops
        if available < hops, replyIsPlaying, holdForLateReference { return nil }
        let taken = min(available, hops)
        var out: [Float] = []
        out.reserveCapacity(hops * hopSamples)
        for _ in 0..<taken { out += aligner.nextHop() }
        if taken < hops {
            out += [Float](repeating: 0, count: (hops - taken) * hopSamples)
            // A finished reply's last partial hop never completes; start the next reply on a clean timeline.
            if !replyIsPlaying { aligner.reset() }
        }
        return (out, taken)
    }
}
