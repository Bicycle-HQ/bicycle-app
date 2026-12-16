import Foundation
import Base

/// Ordered cheapest to smartest so a degradation reads as a number going down.
public enum TurnDetectionTier: Int, Sendable, Comparable {
    case one = 1, two, three

    public static func < (lhs: TurnDetectionTier, rhs: TurnDetectionTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public protocol TurnConfirming: Sendable {
    /// Nil means "no opinion", never "yes": the caller cannot tell a guess from a judgment.
    func speakerHasFinished(_ audio: CapturedAudio) async -> Bool?
    /// `TieredTurnDetector` reads this so an uncertain score can wait for a longer silence.
    func completionScore(_ audio: CapturedAudio) async -> Double?
}

extension TurnConfirming {
    public func completionScore(_ audio: CapturedAudio) async -> Double? {
        await speakerHasFinished(audio).map { $0 ? 1 : 0 }
    }
}

/// Only proposes a candidate; never ends a turn itself.
public protocol SilenceProposing: Sendable {
    func isSilent(_ trailing: TrailingAudio) -> Bool
}

/// No turn may end before speech has occurred, or a quiet room fires a turn end every second.
/// `requiredRunChunks` is 1: 2 rejects a curt "no".
public struct SpeechOnsetGate: Sendable, Equatable {
    public static let measuredRequiredRunChunks = 1

    public let requiredRunChunks: Int
    private var runChunks = 0
    private var open = false

    public init(requiredRunChunks: Int = SpeechOnsetGate.measuredRequiredRunChunks) {
        self.requiredRunChunks = max(1, requiredRunChunks)
    }

    public var isOpen: Bool { open }

    /// An open gate does not re-close on silence; `reset()` is called at turn end.
    @discardableResult
    public mutating func admit(isAboveThreshold: Bool) -> Bool {
        if open { return true }
        runChunks = isAboveThreshold ? runChunks + 1 : 0
        if runChunks >= requiredRunChunks {
            open = true
            runChunks = 0
        }
        return open
    }

    public mutating func reset() {
        runChunks = 0
        open = false
    }
}

/// Barge-in's gate, separate from `SpeechOnsetGate`: a false onset here cuts the reply mid-word.
/// One-word interruptions cannot barge in.
public struct BargeInGate: Sendable, Equatable {
    /// The only value that admits "no wait" and rejects the noise clip.
    public static let measuredRequiredRunChunks = 3
    /// The shortest genuine first partial ("me").
    public static let measuredMinimumPartialCharacters = 2

    public static let minimumPartialWords = 2

    public static let singleWordInterruptions: Set<String> = [
        "cancel", "enough", "hold", "no", "nope", "pause", "stop", "wait",
        "yeah", "yep", "yes",
    ]

    public enum Signal: Sendable, Equatable {
        /// Not `.quiet`: an empty partial mid-run must not read as the room going silent.
        case ignored
        /// Closes any open window, so a cough two seconds ago cannot combine with a syllable now.
        case quiet
        /// The caller stamps its barge-in zero point on the first of these.
        case candidate
        /// Returned exactly once per `reset()`.
        case bargeIn
    }

    public let requiredRunChunks: Int
    public let minimumPartialCharacters: Int
    private var runChunks = 0
    private var fired = false

    public init(
        requiredRunChunks: Int = BargeInGate.measuredRequiredRunChunks,
        minimumPartialCharacters: Int = BargeInGate.measuredMinimumPartialCharacters
    ) {
        self.requiredRunChunks = max(1, requiredRunChunks)
        self.minimumPartialCharacters = max(1, minimumPartialCharacters)
    }

    public mutating func admit(isAboveThreshold: Bool) -> Signal {
        // Mid-barge-in: `.quiet` would make the caller tear down state it still uses.
        guard !fired else { return .ignored }
        guard isAboveThreshold else {
            runChunks = 0
            return .quiet
        }
        runChunks += 1
        guard runChunks >= requiredRunChunks else { return .candidate }
        fired = true
        return .bargeIn
    }

    /// Does not re-arm the gate: an empty partial is not silence.
    public mutating func admit(partial: String) -> Signal {
        guard !fired else { return .ignored }
        guard Self.isMeaningfulPartial(partial, minimumCharacters: minimumPartialCharacters)
        else { return .ignored }
        fired = true
        return .bargeIn
    }

    /// Shared with `InterruptionController`'s pending-reply route, so a one-token echo ("Can") cannot cut a reply.
    public static func isMeaningfulPartial(
        _ partial: String,
        minimumCharacters: Int = BargeInGate.measuredMinimumPartialCharacters
    ) -> Bool {
        let trimmed = partial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minimumCharacters else { return false }
        let words = trimmed
            .lowercased()
            .split { character in
                !character.isLetter && !character.isNumber && character != "'"
            }
        return words.count >= minimumPartialWords
            || (words.count == 1 && singleWordInterruptions.contains(String(words[0])))
    }

    /// Called when a reply starts, when one ends, and after a barge-in.
    public mutating func reset() {
        runChunks = 0
        fired = false
    }
}

public enum TrailingAudio: Sendable, Equatable {
    case silence(TimeInterval)
    case speech
}

/// Pulled only at a candidate: Smart Turn's ~8 s window is too large to push every tick. Empty means abstain.
public typealias TrailingWindowProvider = @Sendable () async -> CapturedAudio

public struct TurnDetectionTuning: Sendable, Equatable {
    /// Aggressive on purpose: paid every turn (Pipecat uses 0.2 s, LiveKit at least 0.25 s).
    public var candidateSilence: TimeInterval

    /// Ends the turn regardless of the confirmer, so one misprediction cannot hang the conversation.
    public var maximumSilence: TimeInterval
    public var finishedScore: Double
    /// Mid-sentence pauses scored 0.50-0.94; finished sentences mostly 0.97-0.99.
    public var confidentScore: Double
    public var uncertainSilence: TimeInterval

    public init(candidateSilence: TimeInterval = 0.2, maximumSilence: TimeInterval = 2.5,
                finishedScore: Double = 0.5, confidentScore: Double = 0.95,
                uncertainSilence: TimeInterval = 0.6) {
        self.candidateSilence = candidateSilence
        self.maximumSilence = maximumSilence
        self.finishedScore = finishedScore
        self.confidentScore = confidentScore
        self.uncertainSilence = uncertainSilence
    }
}

/// A locked class, not an actor: callers read state synchronously after `candidateReached`.
public final class TieredTurnDetector: @unchecked Sendable {
    private let lock = NSLock()

    private let vad: SilenceProposing
    private let confirmer: TurnConfirming?
    private let tier: TurnDetectionTier
    public let tuning: TurnDetectionTuning
    private let trailingWindow: TrailingWindowProvider

    /// Set once the confirmer abstains this silence run; asking again on the same run gives no new answer.
    private var degradedForThisRun = false
    /// Kept so the model is not asked on every tick while the longer silence runs.
    private var uncertainScoreThisRun: Double?

    private var _lastDecisionReason: String?

    public init(
        vad: SilenceProposing,
        confirmer: TurnConfirming?,
        tier: TurnDetectionTier,
        tuning: TurnDetectionTuning = TurnDetectionTuning(),
        trailingWindow: @escaping TrailingWindowProvider = { CapturedAudio(samples: [], sampleRate: 16_000) }
    ) {
        self.vad = vad
        self.confirmer = confirmer
        self.tier = tier
        self.tuning = tuning
        self.trailingWindow = trailingWindow
    }

    /// Falls to `.three` whenever there is no confirmer.
    public var effectiveTier: TurnDetectionTier {
        confirmer == nil ? .three : tier
    }

    public var degradationReason: String? {
        confirmer == nil ? "Smart Turn is not installed" : nil
    }

    public var lastDecisionReason: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastDecisionReason
    }

    /// Returns whether the turn has ended.
    public func candidateReached(trailing: TrailingAudio) async -> Bool {
        guard case let .silence(duration) = trailing, vad.isSilent(trailing) else {
            setUncertainScore(nil)
            return false
        }

        // The ceiling overrides everything, so a mispredicting model cannot deadlock the loop.
        if duration >= tuning.maximumSilence {
            finish(reason: "maximum silence reached", silence: duration, score: uncertainScore())
            return true
        }

        guard duration >= tuning.candidateSilence else {
            return false
        }

        if let confirmer, tier == .two, !isDegraded() {
            let score: Double?
            if let held = uncertainScore() {
                score = held
            } else {
                score = await confirmer.completionScore(await trailingWindow())
            }
            guard let score else {
                // No opinion falls through to the silence rule, never to "yes".
                setDegraded(true)
                return false
            }
            guard score >= tuning.finishedScore else { return false }
            // The score is kept so the model is not asked again on every tick.
            let patient = TurnPatience.isOn
            if score >= tuning.confidentScore {
                if patient, duration < TurnPatience.minimumSilence {
                    setUncertainScore(score)
                    return false
                }
                finish(reason: patient ? "the confirmer judged the speaker finished after the patient silence"
                           : "the confirmer judged the speaker finished",
                       silence: duration, score: score)
                return true
            }
            let uncertainSilence = patient ? TurnPatience.uncertainSilence : tuning.uncertainSilence
            guard duration >= uncertainSilence else {
                setUncertainScore(score)
                return false
            }
            finish(reason: "the confirmer judged the speaker finished after a longer silence",
                   silence: duration, score: score)
            return true
        }

        // The VAD alone waits for the patient silence too.
        if TurnPatience.isOn, duration < TurnPatience.minimumSilence { return false }
        // Tier 3: the VAD candidate alone ends the turn.
        finish(reason: "VAD candidate reached with no confirmation available", silence: duration, score: nil)
        return true
    }

    /// An abstention on the old turn must not force the next turn into Tier 3.
    public func reset() {
        lock.lock()
        degradedForThisRun = false
        uncertainScoreThisRun = nil
        _lastDecisionReason = nil
        lock.unlock()
    }

    private func uncertainScore() -> Double? {
        lock.lock(); defer { lock.unlock() }
        return uncertainScoreThisRun
    }

    private func setUncertainScore(_ value: Double?) {
        lock.lock(); uncertainScoreThisRun = value; lock.unlock()
    }

    private func isDegraded() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return degradedForThisRun
    }

    private func setDegraded(_ value: Bool) {
        lock.lock(); degradedForThisRun = value; lock.unlock()
    }

    private func finish(reason: String, silence: TimeInterval, score: Double?) {
        lock.lock()
        _lastDecisionReason = reason
        degradedForThisRun = false
        uncertainScoreThisRun = nil
        lock.unlock()
        let smart = score.map { String(format: "%.2f", $0) } ?? "-"
        Trace.line("turn end silence=\(String(format: "%.2f", silence)) smart=\(smart) decided=\(reason)")
    }
}

/// Patient listening while the guide tour waits on an open answer; the ceiling still applies.
/// Process-wide because the tour has no handle on the detector.
public enum TurnPatience {
    /// 1.0 s still cut answers at a phrase break; 1.6 s waits through it.
    public static let minimumSilence: TimeInterval = 1.6
    /// Same 1.5x ratio as normal, under the 2.5 s ceiling.
    public static let uncertainSilence: TimeInterval = 2.4

    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var on = false
    }
    private static let box = Box()

    public static var isOn: Bool { box.lock.withLock { box.on } }

    public static func set(_ on: Bool, reason: String) {
        let changed = box.lock.withLock { () -> Bool in
            defer { box.on = on }
            return box.on != on
        }
        guard changed else { return }
        Trace.line("turn patience \(on ? "on" : "off") reason=\(reason)"
                   + " min_silence=\(minimumSilence) uncertain_silence=\(uncertainSilence)")
    }
}
