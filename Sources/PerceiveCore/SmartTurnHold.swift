import Foundation

/// The state machine has no production caller; `Tuning` is live. Its tests record how those
/// constants were derived.
public struct SmartTurnHold: Sendable, Equatable {

    public struct Tuning: Sendable, Equatable {
        /// Well below the flat threshold: decide early, then end or hold.
        public var candidateSilence: TimeInterval
        /// Overrides the model, so one misprediction cannot hang the turn open.
        public var maximumSilence: TimeInterval
        public var completenessThreshold: Float

        /// `converse --smart-turn`'s measured numbers, so the app and harness are tuned
        /// identically.
        public init(
            candidateSilence: TimeInterval = 0.2,
            maximumSilence: TimeInterval = 2.5,
            completenessThreshold: Float = 0.5
        ) {
            self.candidateSilence = candidateSilence
            self.maximumSilence = maximumSilence
            self.completenessThreshold = completenessThreshold
        }
    }

    public enum Step: Sendable, Equatable {
        /// A held pause is reported as speech to keep the turn open.
        case speech
        case quiet
        case ceiling(silence: TimeInterval)
        /// The caller must call `resolve` exactly once for every `consultModel`.
        case consultModel(silence: TimeInterval)
    }

    public enum Resolution: Sendable, Equatable {
        /// `score` is `nil` when the model abstained or threw.
        case endTurn(score: Float?, silence: TimeInterval)
        /// `consecutive` counts decisions during this pause.
        case hold(score: Float, silence: TimeInterval, consecutive: Int)
    }

    public let tuning: Tuning

    /// Without it a silent room is a permanent candidate and the model is consulted forever.
    private var turnOpen = false
    /// Real silence, not what the caller reports while holding.
    private var realSilence: TimeInterval = 0
    private var decisionsThisRun = 0
    /// The silence the decision was taken at, across the caller's model call.
    private var pendingSilence: TimeInterval?

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    public var isHolding: Bool { decisionsThisRun > 0 }

    public var currentSilence: TimeInterval { realSilence }

    /// `elapsed` is wall-clock seconds since the previous chunk.
    public mutating func step(isSpeech: Bool, elapsed: TimeInterval) -> Step {
        if isSpeech {
            turnOpen = true
            realSilence = 0
            decisionsThisRun = 0
            pendingSilence = nil
            return .speech
        }

        guard turnOpen else { return .quiet }

        realSilence += elapsed

        // Before the candidate test, so the ceiling fires even if `maximumSilence < candidateSilence`.
        if realSilence >= tuning.maximumSilence {
            let silence = realSilence
            endTurn()
            return .ceiling(silence: silence)
        }

        guard realSilence >= tuning.candidateSilence else { return .quiet }

        pendingSilence = realSilence
        return .consultModel(silence: realSilence)
    }

    /// `nil` is an abstention: the turn ends, as the flat silence rule would.
    public mutating func resolve(score: Float?) -> Resolution {
        // Defensive: a resolve without a pending consult, or after a reset, reads a current figure instead of crashing.
        let silence = pendingSilence ?? realSilence
        pendingSilence = nil

        guard let score else {
            endTurn()
            return .endTurn(score: nil, silence: silence)
        }

        if score >= tuning.completenessThreshold {
            endTurn()
            return .endTurn(score: score, silence: silence)
        }

        decisionsThisRun += 1
        return .hold(score: score, silence: silence, consecutive: decisionsThisRun)
    }

    /// `turnOpen` goes back to `false`: the next turn has to earn its onset again.
    public mutating func rearm() {
        endTurn()
    }

    /// `turnOpen` must go back to `false`; otherwise the same trailing silence re-triggers the model and splits one utterance into phantom turns.
    private mutating func endTurn() {
        turnOpen = false
        endRun()
    }

    /// Ends the silence run without ending the turn; collapsing it with `endTurn()` causes phantom turns.
    private mutating func endRun() {
        realSilence = 0
        decisionsThisRun = 0
        pendingSilence = nil
    }
}
