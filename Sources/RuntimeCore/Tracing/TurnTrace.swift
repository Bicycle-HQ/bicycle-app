import Foundation

/// A lock, not an actor: stages are marked from several isolation domains, and `mark` must stay synchronous on the hot path.
public final class TurnTrace: @unchecked Sendable {
    public enum Stage: String, Sendable, CaseIterable {
        case endOfUtterance, transcriptFinal, modelFirstToken, firstAudio
        /// The zero point of the barge-in delta: when the reply was first suspected of being talked over.
        case bargeInHeard
        /// Stamped where `VoiceConversation` calls `speech.interrupt()`.
        case bargeIn
    }

    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var stamps: [Stage: TimeInterval] = [:]

    public init(clock: @escaping @Sendable () -> TimeInterval) { self.clock = clock }

    public func mark(_ stage: Stage) {
        mark(stage, at: clock())
    }

    /// For barge-in: the caller stamps the candidate time only when the gate fires, so a rejected candidate leaves no stale stamp.
    public func mark(_ stage: Stage, at time: TimeInterval) {
        let now = time
        lock.lock(); defer { lock.unlock() }
        // First write wins: overwriting would hide a caller bug behind a plausible number.
        if stamps[stage] == nil { stamps[stage] = now }
    }

    public var summary: String {
        lock.lock(); defer { lock.unlock() }
        guard let zero = stamps[.endOfUtterance] else { return "no end-of-utterance recorded" }
        func delta(_ stage: Stage) -> String {
            guard let at = stamps[stage] else { return "—" }
            return "\(Int((at - zero) * 1000))ms"
        }
        var line = "eou→asr \(delta(.transcriptFinal))"
            + " · eou→ttft \(delta(.modelFirstToken))"
            + " · eou→audio \(delta(.firstAudio))"
        // Measured from `.bargeInHeard`, and rounded (not truncated) to agree with `bargeInDelayMilliseconds`.
        if let heard = stamps[.bargeInHeard], let stopped = stamps[.bargeIn] {
            line += " · heard→bargeIn \(Int(((stopped - heard) * 1000).rounded()))ms"
        }
        return line
    }

    /// `nil` on a turn that was never interrupted.
    public var bargeInDelayMilliseconds: Int? {
        lock.lock(); defer { lock.unlock() }
        guard let heard = stamps[.bargeInHeard], let stopped = stamps[.bargeIn] else { return nil }
        return Int(((stopped - heard) * 1000).rounded())
    }
}
