import Foundation
import Base

/// Bounded current-turn audio for Smart Turn: the VAD bit alone cannot tell whether a pause ends a sentence.
private actor TrailingAudioWindow {
    private static let maximumSeconds: Double = 8
    private var samples: [Float] = []
    private var sampleRate: Double = 16_000

    func append(_ audio: CapturedAudio) {
        guard audio.sampleRate > 0 else { return }
        if !samples.isEmpty, audio.sampleRate != sampleRate {
            samples.removeAll(keepingCapacity: true)
        }
        sampleRate = audio.sampleRate
        samples.append(contentsOf: audio.samples)
        let maximum = Int((sampleRate * Self.maximumSeconds).rounded())
        if samples.count > maximum { samples.removeFirst(samples.count - maximum) }
    }

    func snapshot() -> CapturedAudio { CapturedAudio(samples: samples, sampleRate: sampleRate) }
    func reset() { samples.removeAll(keepingCapacity: true) }
}

/// `Bool`, not a probability: the silence threshold and onset/barge-in run lengths were measured
/// against it.
public protocol VoiceActivityClassifying: Sendable {
    func classify(_ audio: CapturedAudio) async throws -> Bool
}

/// Forwards every `AudioFrame` unconditionally: the ASR needs the same audio, including silence.
public actor VADProcessor: FrameProcessor {
    /// Elapsed time since the turn opened, since the pipeline, not this processor, holds the turn's audio.
    public static let capSeconds: TimeInterval = 30

    private let classifier: any VoiceActivityClassifying
    private let detector: TieredTurnDetector
    private let trailingWindow: TrailingAudioWindow
    private let now: @Sendable () async -> TimeInterval

    /// Whether a turn may be open at all.
    private var onsetGate = SpeechOnsetGate()

    /// `nil` while no turn is open; read against `now()` for the 30 s cap.
    private var turnStartedAt: TimeInterval?
    private var silenceSeconds: TimeInterval = 0
    private var lastTick: TimeInterval?

    /// Lets a suspended `process` detect an interruption on resume; otherwise the next turn starts
    /// with the gate open and skips `UserStartedSpeakingFrame`.
    private var turnToken = UUID()

    public init(
        classifier: any VoiceActivityClassifying,
        confirmer: (any TurnConfirming)? = nil,
        tier: TurnDetectionTier = .three,
        tuning: TurnDetectionTuning = TurnDetectionTuning(candidateSilence: 0.9),
        clock: @escaping @Sendable () async -> TimeInterval = { Date().timeIntervalSinceReferenceDate }
    ) {
        self.classifier = classifier
        self.now = clock
        let window = TrailingAudioWindow()
        self.trailingWindow = window
        self.detector = TieredTurnDetector(
            vad: PassthroughSilenceGate(),
            confirmer: confirmer,
            tier: tier,
            tuning: tuning,
            trailingWindow: { await window.snapshot() }
        )
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let audioFrame = frame as? AudioFrame else { return .pass }

        let tokenAtEntry = turnToken

        // Collected before classification suspends.
        await trailingWindow.append(audioFrame.audio)

        // Forwarded first, outside the token check: the downstream node's epoch check refuses stale audio.
        await push(audioFrame)

        // A dropped VAD chunk degrades only this window.
        guard let isAboveThreshold = try? await classifier.classify(audioFrame.audio) else {
            return .consumed
        }

        // An interruption landed during `classify`: this verdict belongs to the talked-over turn.
        guard turnToken == tokenAtEntry else { return .consumed }

        await push(VoiceActivityFrame(
            probability: isAboveThreshold ? 1.0 : 0.0,
            isAboveThreshold: isAboveThreshold
        ))

        let tick = await now()
        // A pre-barge-in clock reading must not become the next turn's `turnStartedAt`.
        guard turnToken == tokenAtEntry else { return .consumed }

        if !onsetGate.isOpen {
            // While closed, the detector is never consulted, so a silent room never reaches it.
            guard onsetGate.admit(isAboveThreshold: isAboveThreshold) else {
                return .consumed
            }
            turnStartedAt = tick
            silenceSeconds = 0
            lastTick = tick
            ReplayInput.line("speech_start")
            await push(UserStartedSpeakingFrame())
        }

        // A barge-in can open the gate without a tick; the cap then starts at the next chunk.
        if turnStartedAt == nil { turnStartedAt = tick }
        let elapsedSinceLastTick = lastTick.map { tick - $0 } ?? 0
        lastTick = tick

        let trailing: TrailingAudio
        if isAboveThreshold {
            silenceSeconds = 0
            trailing = .speech
        } else {
            silenceSeconds += elapsedSinceLastTick
            trailing = .silence(silenceSeconds)
        }

        var stopReason: StopReason?
        if await detector.candidateReached(trailing: trailing) {
            stopReason = .silence
        } else if let startedAt = turnStartedAt, tick - startedAt >= Self.capSeconds {
            stopReason = .cap
        }

        // A semantic confirmation can suspend; an old verdict must not end the fresh turn.
        guard turnToken == tokenAtEntry else { return .consumed }

        guard let stopReason else { return .consumed }

        ReplayInput.line("speech_stop", [("reason", "\(stopReason)"),
                                         ("silence", String(format: "%.3f", silenceSeconds))])
        await push(UserStoppedSpeakingFrame(
            reason: stopReason,
            decisionReason: detector.lastDecisionReason,
            silenceSeconds: silenceSeconds))
        // Re-arm now so the next chunk reopens the gate without waiting for a pause.
        await rearmForNextTurn()
        return .consumed
    }

    public func interrupted(push: Push) async {
        // Minted only here: minting in `rearmForNextTurn` would make a normal turn end invalidate its own delivery.
        turnToken = UUID()
        await rearmForNextTurn()
    }

    /// A barge-in's speech starts the next turn, so the gate is opened, not reset. It may already
    /// be closed when the barge-in's words ended their turn first.
    public func interrupted(reason: InterruptionReason, push: Push) async {
        guard case .bargeIn = reason else {
            await interrupted(push: push)
            return
        }

        turnToken = UUID()
        if !onsetGate.isOpen {
            onsetGate.admit(isAboveThreshold: true)
            turnStartedAt = nil
        }
        // Keep the trailing waveform so the next silent chunks close the interrupted utterance.
        silenceSeconds = 0
        lastTick = nil
        detector.reset()
    }

    private func rearmForNextTurn() async {
        onsetGate.reset()
        silenceSeconds = 0
        turnStartedAt = nil
        lastTick = nil
        detector.reset()
        await trailingWindow.reset()
    }

    /// A passthrough: duration is tracked here, so the detector only asks whether the window is silence.
    private struct PassthroughSilenceGate: SilenceProposing {
        func isSilent(_ trailing: TrailingAudio) -> Bool {
            if case .silence = trailing { return true }
            return false
        }
    }
}
