import Foundation

/// Pairs input level with recogniser output per window: empty partials alone cannot tell a silent room from a canceller eating speech.
public struct NearEndLevelSummary: Sendable, Equatable {
    public let chunks: Int
    /// Equal to `chunks` means all double-talk; `0` is the baseline.
    public let speakingChunks: Int
    public let meanDBFS: Float
    /// Spread shows a canceller clamping down mid-window.
    public let peakDBFS: Float
    public let floorDBFS: Float
    public let textPartials: Int
    public let emptyPartials: Int

    public init(
        chunks: Int, speakingChunks: Int,
        meanDBFS: Float, peakDBFS: Float, floorDBFS: Float,
        textPartials: Int, emptyPartials: Int
    ) {
        self.chunks = chunks
        self.speakingChunks = speakingChunks
        self.meanDBFS = meanDBFS
        self.peakDBFS = peakDBFS
        self.floorDBFS = floorDBFS
        self.textPartials = textPartials
        self.emptyPartials = emptyPartials
    }

    public var line: String {
        String(
            format: "nearEnd chunks=%d speaking=%d rms mean=%.1f peak=%.1f floor=%.1f dBFS partials=%d/%d",
            chunks, speakingChunks, meanDBFS, peakDBFS, floorDBFS, textPartials, chunks)
    }
}

/// Per-window input RMS (after Apple's voice processing) beside the recogniser's partial; a 10-chunk window is ~2.5 s.
public struct NearEndLevelMeter: Sendable {
    /// Instead of `-inf`, which breaks log parsing.
    public static let silenceFloorDBFS: Float = -120

    public let window: Int

    private var count = 0
    private var speaking = 0
    private var sumDB: Float = 0
    private var peak: Float = -.greatestFiniteMagnitude
    private var floor: Float = .greatestFiniteMagnitude
    private var withText = 0

    public init(window: Int = 10) {
        self.window = max(1, window)
    }

    public static func rms(of samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sum: Double = 0
        for sample in samples { sum += Double(sample) * Double(sample) }
        return Float((sum / Double(samples.count)).squareRoot())
    }

    public static func decibels(rms: Float) -> Float {
        guard rms > 0 else { return silenceFloorDBFS }
        return max(silenceFloorDBFS, 20 * log10(rms))
    }

    /// Returns a summary on the chunk that completes a window.
    public mutating func observe(
        rms: Float, partial: String, isReplyPlaying: Bool
    ) -> NearEndLevelSummary? {
        let db = Self.decibels(rms: rms)
        count += 1
        sumDB += db
        peak = max(peak, db)
        floor = min(floor, db)
        if isReplyPlaying { speaking += 1 }
        if !partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { withText += 1 }

        guard count >= window else { return nil }
        let summary = NearEndLevelSummary(
            chunks: count, speakingChunks: speaking,
            meanDBFS: sumDB / Float(count), peakDBFS: peak, floorDBFS: floor,
            textPartials: withText, emptyPartials: count - withText)
        reset()
        return summary
    }

    /// Called on interruption so a window never straddles a barge-in.
    public mutating func reset() {
        count = 0
        speaking = 0
        sumDB = 0
        peak = -.greatestFiniteMagnitude
        floor = .greatestFiniteMagnitude
        withText = 0
    }
}
