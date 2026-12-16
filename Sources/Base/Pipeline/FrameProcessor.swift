import Foundation

// MARK: - What an author writes

/// Pass-through is structural: the node forwards anything a processor does not consume, so a forgotten branch passes the frame on.
public enum FrameDisposition: Sendable {
    case pass
    /// The processor took ownership; anything it wants emitted, it pushed.
    case consumed
}

/// What an author writes: pure logic, no queue, epoch or task. Conformers are actors.
/// Suspend with `await`, never park: never hold a lock, semaphore or progress-dependent continuation across a suspension.
public protocol FrameProcessor: Actor {
    /// Return `.pass` for anything not consumed. `push` is the only way to emit anything else.
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition

    /// Called on `StartInterruptionFrame` after the node cancelled in-flight work and flushed its queue. Reset per-turn state here.
    /// It can interleave with the old turn's suspended `process`: side effects after an `await` must use a per-turn box
    /// the reset replaces, not empties. Default: no-op.
    func interrupted(push: Push) async

    /// Defaults to the reason-less overload. `VADProcessor` uses `.bargeIn` to keep the speech that interrupted.
    func interrupted(reason: InterruptionReason, push: Push) async
}

extension FrameProcessor {
    public func interrupted(push: Push) async {}
    public func interrupted(reason: InterruptionReason, push: Push) async {
        await interrupted(push: push)
    }
}

// MARK: - Where audio and voice activity stop

/// Past this processor, `AudioFrame` and `VoiceActivityFrame` go only to `AudioPathReader`s and the live caption straight to the tail, so neither waits behind a reply.
public protocol AudioPathEnd {}

/// A processor after the audio path's end that reads audio or VAD frames.
public protocol AudioPathReader {
    nonisolated var readsAudioFrames: Bool { get }
    nonisolated var readsVoiceActivity: Bool { get }
}

extension AudioPathReader {
    public nonisolated var readsAudioFrames: Bool { false }
    public nonisolated var readsVoiceActivity: Bool { false }
}

/// The only way out of a processor. Stamped with its delivery's epoch, so a processor resuming after an interruption
/// has its output dropped downstream.
public struct Push: Sendable {
    private let emit: @Sendable (any Frame, Direction) async -> Void

    public init(emit: @escaping @Sendable (any Frame, Direction) async -> Void) {
        self.emit = emit
    }

    public func callAsFunction(_ frame: any Frame, _ direction: Direction = .downstream) async {
        await emit(frame, direction)
    }
}
