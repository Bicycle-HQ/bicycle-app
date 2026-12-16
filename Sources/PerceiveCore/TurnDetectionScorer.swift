import Foundation

/// Scores a turn detector against fixtures; here, not in `VoiceCheck`, because an executable target cannot be tested.
public enum TurnDetectionScorer {
    /// `observedLatenciesMs` has one value per observed end, not per expected one.
    public struct ClipResult: Sendable, Equatable {
        public var expectedTurnEnds: Int
        public var speechEndMs: Int
        public var observedLatenciesMs: [Int]

        public init(expectedTurnEnds: Int, speechEndMs: Int, observedLatenciesMs: [Int]) {
            self.expectedTurnEnds = expectedTurnEnds
            self.speechEndMs = speechEndMs
            self.observedLatenciesMs = observedLatenciesMs
        }
    }

    public struct Summary: Sendable, Equatable {
        public var falseEnds: Int
        public var missedEnds: Int
        public var earlyEnds: Int
        /// `nil`, not `0`, when nothing was observed: a zero would look measured.
        public var medianLatencyMs: Int?

        public init(falseEnds: Int, missedEnds: Int, earlyEnds: Int, medianLatencyMs: Int?) {
            self.falseEnds = falseEnds
            self.missedEnds = missedEnds
            self.earlyEnds = earlyEnds
            self.medianLatencyMs = medianLatencyMs
        }
    }

    /// The sign of `observed - expected` puts the gap in false or missed ends. `earlyEnds`
    /// discriminates: drivers stop at the first end, so `falseEnds` reads 0.
    public static func score(_ clips: [ClipResult]) -> Summary {
        var falseEnds = 0
        var missedEnds = 0
        var earlyEnds = 0
        var latencies: [Int] = []
        latencies.reserveCapacity(clips.reduce(0) { $0 + $1.observedLatenciesMs.count })

        for clip in clips {
            let observed = clip.observedLatenciesMs.count
            if observed > clip.expectedTurnEnds {
                falseEnds += observed - clip.expectedTurnEnds
            } else if observed < clip.expectedTurnEnds {
                missedEnds += clip.expectedTurnEnds - observed
            }
            earlyEnds += clip.observedLatenciesMs.filter { $0 < clip.speechEndMs }.count
            latencies.append(contentsOf: clip.observedLatenciesMs)
        }

        return Summary(
            falseEnds: falseEnds, missedEnds: missedEnds, earlyEnds: earlyEnds,
            medianLatencyMs: median(of: latencies))
    }

    /// Even counts average the two middle values; empty returns `nil`, not `0`.
    static func median(of values: [Int]) -> Int? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return Int((Double(sorted[mid - 1] + sorted[mid]) / 2).rounded())
        }
        return sorted[mid]
    }
}
