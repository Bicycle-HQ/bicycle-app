import Foundation

// Carries `SpeechQueue`'s utterance id into the player and the device callback, so frames are reported per utterance.

/// How much of a reply the person heard, estimated from played time (Nari has no word timestamps).
public struct HeardEstimate: Sendable, Equatable {
    /// Seconds the device reported played.
    public let playedSeconds: Double
    /// Cut back to a whole word. Empty when too little played to count.
    public let text: String

    public init(playedSeconds: Double, text: String) {
        self.playedSeconds = playedSeconds
        self.text = text
    }
}

/// The queue's minted id, the `TTSTextFrame` owner, and the text as handed to the synthesiser.
public struct UtteranceTag: Sendable, Equatable {
    public let id: Int
    public let owner: String?
    public let text: String

    public init(id: Int, owner: String?, text: String) {
        self.id = id
        self.owner = owner
        self.text = text
    }
}

/// Reported once per enqueue that asked for it: when its last frame left the device, or when cut.
public struct UtterancePlayback: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case complete
        /// Ended early (barge-in, answered question, timeout), or never produced a frame.
        case cut
    }

    public let tag: UtteranceTag
    public let outcome: Outcome
    /// 0 when the player has no frames to count (system voice).
    public let framesGenerated: Int
    public let framesPlayed: Int
    /// Synthesiser sub-chunks started, of how many it split the text into. `(0, 0)` when unknown.
    public let chunksStarted: Int
    public let chunkCount: Int
    /// Set when the player only estimates from played time (Bicycle Cloud); PocketTTS is exact per text and leaves it nil.
    public let heard: HeardEstimate?
    /// True on every report from an estimating player (Bicycle Cloud), complete ones included.
    public let isEstimated: Bool

    public init(tag: UtteranceTag, outcome: Outcome,
                framesGenerated: Int = 0, framesPlayed: Int = 0,
                chunksStarted: Int = 0, chunkCount: Int = 0,
                heard: HeardEstimate? = nil, isEstimated: Bool = false) {
        self.tag = tag
        self.outcome = outcome
        self.framesGenerated = framesGenerated
        self.framesPlayed = framesPlayed
        self.chunksStarted = chunksStarted
        self.chunkCount = chunkCount
        self.heard = heard
        self.isEstimated = isEstimated
    }

    public var id: Int { tag.id }
    public var owner: String? { tag.owner }
    public var text: String { tag.text }
    public var isComplete: Bool { outcome == .complete }

    /// Words around the estimated cut, `|` at the estimate. `nil` when complete or no frame was generated.
    public var cutExcerpt: String? {
        guard outcome == .cut, framesGenerated > 0 else { return nil }
        let characters = Array(text)
        guard !characters.isEmpty else { return nil }
        let fraction = min(1, Double(framesPlayed) / Double(framesGenerated))
        let at = min(characters.count, Int((Double(characters.count) * fraction).rounded()))
        let start = max(0, at - 28)
        let end = min(characters.count, at + 16)
        var excerpt = String(characters[start..<at]) + "|" + String(characters[at..<end])
        if start > 0 { excerpt = "…" + excerpt }
        if end < characters.count { excerpt += "…" }
        return excerpt
    }

    /// The estimated played part of `text`, by the same fraction as `cutExcerpt`; for history commits.
    public var playedPrefix: String {
        switch outcome {
        case .complete:
            return text
        case .cut:
            guard framesGenerated > 0 else { return "" }
            let characters = Array(text)
            guard !characters.isEmpty else { return "" }
            let fraction = min(1, Double(framesPlayed) / Double(framesGenerated))
            let at = min(characters.count, Int((Double(characters.count) * fraction).rounded()))
            return String(characters[0..<at])
        }
    }

    /// Every frame count in this type is in 80 ms frames.
    public static let frameMilliseconds = 80

    /// `UTTERANCE #4 owner=… PLAYED 23/109 frames — cut at ~"…"`.
    public var traceLine: String {
        var line = "UTTERANCE #\(id) owner=\(owner ?? "-")"
        switch outcome {
        case .complete where framesGenerated == 0:
            line += " PLAYED — complete (no frame counts on this player)"
        case .complete:
            line += " PLAYED \(framesPlayed)/\(framesGenerated) frames — complete"
        case .cut where framesGenerated == 0:
            line += " PLAYED 0/0 frames — cut before any audio was generated"
        case .cut:
            line += " PLAYED \(framesPlayed)/\(framesGenerated) frames — cut at ~\"\(cutExcerpt ?? "")\""
        }
        if chunkCount > 0 { line += " chunks=\(chunksStarted)/\(chunkCount)" }
        line += " text=\"\(SpeechTrace.clamp(text, to: 100))\""
        return line
    }
}
