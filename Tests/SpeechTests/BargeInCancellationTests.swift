import XCTest
@testable import Base
@testable import Perceive
@testable import TestSupport

// The barge-in cancellation defect, pinned at all three layers it spans. Cancellation is cooperative, so the
// traversal continues, but every `interrupted(...)` after that point runs with `Task.isCancelled == true`.

// MARK: - Doubles

/// Raises `StartInterruptionFrame` from `process`, exactly as `InterruptionController` does when `BargeInGate` fires.
actor BargeInRaiser: FrameProcessor {
    private var hasRaised = false

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard frame is ProbeFrame, !hasRaised else { return .pass }
        hasRaised = true
        await push(StartInterruptionFrame(reason: .bargeIn))
        return .pass
    }
}

/// Records the cancellation state of whatever task the reset cascade is running on.
actor CancellationWitness: FrameProcessor {
    private(set) var cancelledDuringInterrupted: Bool?
    private(set) var interruptions = 0

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }

    func interrupted(push: Push) async {
        await record()
    }

    func interrupted(reason: InterruptionReason, push: Push) async {
        await record()
    }

    private func record() async {
        interruptions += 1
        cancelledDuringInterrupted = Task.isCancelled
    }
}

/// A transcriber that models a cancellation-aware CoreML session: `append` throws `CancellationError` when
/// the calling task is already cancelled, and succeeds otherwise.
actor CancellationAwareTranscriber: StreamingTranscribing {
    private(set) var appended: [CapturedAudio] = []
    private(set) var resetCount = 0
    private(set) var appendsRejectedByCancellation = 0
    private var confirmed = ""

    /// Everything appended since the last `reset` — the audio a real model session would actually have heard
    /// for the current turn.
    private(set) var appendedSinceReset: [CapturedAudio] = []

    func setConfirmed(_ text: String) { confirmed = text }

    func append(_ audio: CapturedAudio) async throws {
        if Task.isCancelled {
            appendsRejectedByCancellation += 1
            throw CancellationError()
        }
        appended.append(audio)
        appendedSinceReset.append(audio)
    }

    func volatileTranscript() async -> String { "" }
    func confirmTranscript() async throws -> String { confirmed }

    func reset() async {
        resetCount += 1
        appendedSinceReset.removeAll()
    }
}

/// Give already-scheduled `Task`s a turn before asserting on a state that a pending task would change.
private func settleScheduledTasks() async {
    for _ in 0..<20 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(50))
    for _ in 0..<20 { await Task.yield() }
}

private func audio() -> AudioFrame {
    AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.02, count: 160), sampleRate: 16_000))
}

// MARK: - Tests

final class BargeInCancellationTests: XCTestCase {

    // MARK: Fix 1 — the cascade must not observe its own cancellation

    /// The root cause, isolated from ASR entirely.
    func testResetCascadeDoesNotRunOnATaskItHasCancelled() async {
        let witness = CancellationWitness()
        let pipeline = await ScriptedPipeline.make([
            PassThroughProcessor(),
            BargeInRaiser(),
            witness,
            PassThroughProcessor(),
        ])

        await pipeline.push(ProbeFrame(1))
        await pipeline.settle()

        let interruptions = await witness.interruptions
        XCTAssertEqual(interruptions, 1, "the raise must have produced exactly one reset cascade")

        let cancelled = await witness.cancelledDuringInterrupted
        XCTAssertEqual(
            cancelled, false,
            """
            `interrupted` ran on a cancelled task. The cascade cancelled the \
            consumer it is itself executing on, so every reset after the \
            raiser — including the ASR replay — is poisoned before it starts.
            """
        )
    }

    /// The same defect via `Pipeline.interrupt(reason:)`, which is the path a caller outside the chain uses.
    func testInterruptFromOutsideTheChainWasNeverCancelled() async {
        let witness = CancellationWitness()
        let pipeline = await ScriptedPipeline.make([witness, PassThroughProcessor()])

        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()

        let cancelled = await witness.cancelledDuringInterrupted
        XCTAssertEqual(cancelled, false)
    }

    /// With the replay design this pinned "preserved audio reaches a live session"; the replay is gone (see
    /// `BargeInContinuityTests` — a barge-in keeps the warm session), so it now pins the two things that must
    /// still be true when the barge-in is raised from inside the chain: nothing the ASR does is refused by
    /// cancellation, and the session survives untouched.
    func testBargeInFromInsideTheChainNeitherCancelsNorResetsTheASR() async {
        let transcriber = CancellationAwareTranscriber()
        let pipeline = await ScriptedPipeline.make([
            BargeInRaiser(),
            ASRProcessor(transcriber: transcriber),
            PassThroughProcessor(),
        ])

        // Pre-roll: VAD forwards audio before it announces onset, so a short interruption can live entirely
        // in these chunks.
        await pipeline.push(audio())
        await pipeline.push(audio())
        await pipeline.push(audio())
        await pipeline.push(UserStartedSpeakingFrame())
        await pipeline.settle()

        // The barge-in, raised from inside the chain.
        await pipeline.push(ProbeFrame(1))
        await pipeline.settle()

        let rejected = await transcriber.appendsRejectedByCancellation
        XCTAssertEqual(rejected, 0, "an ASR append was refused by cancellation during the cascade")

        let resets = await transcriber.resetCount
        XCTAssertEqual(resets, 0, "a barge-in reset the warm session it needed")

        let heard = await transcriber.appended.count
        XCTAssertEqual(heard, 3, "each chunk reaches the model exactly once — no replay")
    }

    // MARK: Fix 2 — reset drains the in-flight inference instead of racing it

    /// `StreamingEouAsrManager.process` mutates encoder cache state AFTER `try await
    /// streamingEncoder.prediction(...)` returns ("C. Update States (Loopback)").
    func testResetWaitsForTheInFlightInferenceToFinish() async {
        let serializer = InferenceSerializer()
        let probe = InferenceProbe()

        let running = Task {
            try await serializer.run { await probe.slowWork() }
        }
        await probe.waitUntilStarted()

        await serializer.drain()

        let finished = await probe.didFinish
        XCTAssertTrue(
            finished,
            "drain() returned while the model operation was still in flight"
        )
        _ = try? await running.value
    }

    /// The caller's cancellation must not reach the model mid-decode: that is what produced
    /// `CancellationError` from inside FluidAudio.
    func testInferenceSurvivesCancellationOfItsCaller() async {
        let serializer = InferenceSerializer()
        let probe = InferenceProbe()

        let caller = Task {
            try await serializer.run { await probe.slowWork() }
        }
        await probe.waitUntilStarted()
        caller.cancel()

        await serializer.drain()

        let cancelledInside = await probe.observedCancellation
        XCTAssertEqual(
            cancelledInside, false,
            "the caller's cancellation reached the model operation"
        )
        let finished = await probe.didFinish
        XCTAssertTrue(finished, "the model operation was abandoned mid-flight")
        _ = try? await caller.value
    }

    /// A failing operation reports to its OWN caller, and to nobody else.
    func testAFailingOperationThrowsToItsOwnCaller() async {
        let serializer = InferenceSerializer()

        struct Boom: Error {}
        do {
            try await serializer.run { throw Boom() }
            XCTFail("expected the failing operation to throw to its own caller")
        } catch is Boom {
            // expected
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        let probe = InferenceProbe()
        do {
            try await serializer.run { await probe.quickWork() }
        } catch {
            XCTFail("the serializer refused work after a failure: \(error)")
        }
        let finished = await probe.didFinish
        XCTAssertTrue(finished)
    }

    /// The defect, which only exists while the predecessor is STILL IN FLIGHT. When that await throws, the
    /// clear below it never runs *and* the error is delivered to a caller that did not submit the work: the
    /// next audio chunk is rejected with the previous chunk's error, and the stale entry is still there for
    /// the chunk after that.
    func testAPredecessorsFailureIsNotDeliveredToTheNextCaller() async {
        let serializer = InferenceSerializer()
        let gate = InferenceProbe()

        struct Boom: Error {}
        let predecessor = Task {
            try await serializer.run {
                await gate.gatedWork()
                throw Boom()
            }
        }
        await gate.waitUntilStarted()

        // Arrives while the predecessor is still inside its operation, so it observes a populated slot rather
        // than an already-cleared one.
        let follower = Task { () -> Error? in
            do {
                try await serializer.run {}
                return nil
            } catch {
                return error
            }
        }
        await settleScheduledTasks()

        await gate.release()

        let delivered = await follower.value
        XCTAssertNil(
            delivered,
            "the predecessor's error was delivered to a caller that did not submit it: \(delivered!)"
        )
        _ = try? await predecessor.value

        // And the slot is not left holding a finished failing task.
        let probe = InferenceProbe()
        do {
            try await serializer.run { await probe.quickWork() }
        } catch {
            XCTFail("the serializer stayed wedged after the failure: \(error)")
        }
        let finished = await probe.didFinish
        XCTAssertTrue(finished)
    }
}

// MARK: - Supporting doubles

/// Stands in for one CoreML inference: observable start, observable finish, and it reports whether
/// cancellation reached it.
actor InferenceProbe {
    private(set) var didFinish = false
    private(set) var observedCancellation: Bool?
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false
    private var hasStarted = false

    func slowWork() async {
        markStarted()
        // Long enough that the test's cancel lands inside it; polled rather than slept-through so the check
        // is what the assertion reads.
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(5))
            if Task.isCancelled { observedCancellation = true }
        }
        if observedCancellation == nil { observedCancellation = false }
        didFinish = true
    }

    func quickWork() async {
        markStarted()
        didFinish = true
    }

    /// Starts, then parks until `release`.
    func gatedWork() async {
        markStarted()
        if !isReleased {
            await withCheckedContinuation { continuation in
                releaseContinuations.append(continuation)
            }
        }
        didFinish = true
    }

    func release() {
        isReleased = true
        for continuation in releaseContinuations { continuation.resume() }
        releaseContinuations.removeAll()
    }

    private func markStarted() {
        hasStarted = true
        for continuation in startedContinuations { continuation.resume() }
        startedContinuations.removeAll()
    }

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { continuation in
            startedContinuations.append(continuation)
        }
    }
}
