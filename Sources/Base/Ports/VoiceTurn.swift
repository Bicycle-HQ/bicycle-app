import Foundation

public protocol AudioCapturing: Sendable {
    func startCapture() throws
    func stopCapture() throws -> CapturedAudio
}

/// Speech to text. Implemented over FluidAudio's Parakeet in the app target.
public protocol SpeechTranscribing: Sendable {
    /// Pays model compile cost up front, behind a progress line, not on the first utterance. No-op by default.
    func prepare() async throws
    func transcribe(_ audio: CapturedAudio) async throws -> String
}

extension SpeechTranscribing {
    public func prepare() async throws {}
}

/// Plays exactly one utterance and returns when its audio has finished. Ordering belongs to `SpeechSynthesizing`.
public protocol UtterancePlaying: Sendable {
    /// `isMidSentence` tells PocketTTS whether the text ends a sentence.
    /// `onStart` fires once, when this utterance's audio actually begins (the `eou→audio` signal).
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async
    /// A requirement, not an extension method, so calls through `any UtterancePlaying` reach the conformer.
    func play(_ chunk: SpeechChunk, kind: PlaybackKind,
              onStart: @escaping @Sendable () -> Void) async
    /// `async` so an actor can conform while mutating its own state (Swift 6 rejects a sync requirement).
    func cancelCurrent() async
}

/// An utterance player that keeps one synthesis session open for a whole reply.
/// `beginReply` returns `false` when the backend is not ready; `SpeechQueue` then uses plain `play`.
public protocol ReplyStreamingUtterancePlaying: UtterancePlaying {
    /// `onStart` must fire when the first generated frame reaches the audio device.
    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool
    /// A requirement for the existential-dispatch reason on `UtterancePlaying.play(_:kind:onStart:)`.
    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool
    /// Must return as soon as the text is accepted; audio is consumed concurrently.
    func enqueueReply(_ chunk: SpeechChunk) async
    /// `onPlayed` fires exactly once: when the text's last frame left the device, or on cancel.
    /// A requirement (existential dispatch); the default never reports.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async
    /// `onStarted` fires at most once, only when the text's audio reached the device. Default never fires it.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async
    /// Must not wait for the audible tail: mic and barge-in stay live while it drains.
    /// `onPlaybackFinished` fires once the tail has left the player, unless cancelled first.
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async
    /// `onDrained` fires at most once, before `onPlaybackFinished`, when every scheduled sample played with input closed.
    /// Default fires it with `onPlaybackFinished`.
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                     onDrained: @escaping @Sendable () -> Void) async
    /// Silences output at once, synchronously, ahead of the barge-in's `cancelCurrent()`. No-op default.
    func silenceNow()
    /// Device-confirmed playback of the current reply, excluding stalls. nil when there is no live counter.
    var playedReplySeconds: Double? { get }
    func resetReplyPlayback()
    /// Whether the last drain was known rather than inferred from a quiet window. Default `true`.
    var lastDrainWasCertain: Bool { get }
}

/// Defaults so every conformer compiles. `FallbackUtterancePlayer` overrides them to implement the notification-voice policy.
public extension UtterancePlaying {
    func play(_ chunk: SpeechChunk, kind: PlaybackKind,
              onStart: @escaping @Sendable () -> Void) async {
        await play(chunk, onStart: onStart)
    }
}

public extension ReplyStreamingUtterancePlaying {
    func silenceNow() {}
    var playedReplySeconds: Double? { nil }
    func resetReplyPlayback() {}
    var lastDrainWasCertain: Bool { true }

    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool {
        await beginReply(onStart: onStart)
    }

    /// Never reports; `ConfirmationGate` bounds that with its own ceiling.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        await enqueueReply(chunk)
    }

    /// No start for later texts; the reply's first text starts from `beginReply`'s `onStart`.
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onStarted: @escaping @Sendable () -> Void,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        await enqueueReply(chunk, tag: tag, onPlayed: onPlayed)
    }

    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void,
                     onDrained: @escaping @Sendable () -> Void) async {
        await finishReply(onPlaybackFinished: {
            onDrained()
            onPlaybackFinished()
        })
    }
}

/// Speaks a sequence of utterances in order, and can be silenced at once.
public protocol SpeechSynthesizing: Sendable {
    /// Returns immediately, well before audio starts; `onStart` fires once when sound begins.
    func enqueue(_ chunk: SpeechChunk, onStart: (@Sendable () -> Void)?) async
    /// Drops everything queued and stops the current utterance (barge-in).
    func interrupt() async
    var isSpeaking: Bool { get async }
}

extension SpeechSynthesizing {
    public func enqueue(_ chunk: SpeechChunk) async {
        await enqueue(chunk, onStart: nil)
    }
}
