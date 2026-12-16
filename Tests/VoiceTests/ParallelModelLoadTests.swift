import Foundation
import Testing
@testable import Runtime

/// Pressing Talk loaded three independent models one after another — turn detector, then recogniser, then
/// synthesis — and the owner waited for the sum: turn detector ready at 1 s, recogniser at 25 s, synthesis at
/// 44 s.
@Suite("The three conversation model loads run at once")
struct ParallelModelLoadTests {

    /// Shared by the three loads under test.
    private actor Recorder {
        private(set) var readyOrder: [ModelLoadStage] = []
        private(set) var cancelled: Set<ModelLoadStage> = []

        func noteReady(_ stage: ModelLoadStage) { readyOrder.append(stage) }
        func noteCancelled(_ stage: ModelLoadStage) { cancelled.insert(stage) }
    }

    private struct LoadFailure: Error, Equatable {
        let stage: String
    }

    /// Sleeps until the surrounding task is cancelled, then records which load it was and rethrows — the
    /// shape a cancellable model load has.
    private static func sleepUntilCancelled(
        _ stage: ModelLoadStage, _ recorder: Recorder
    ) async throws {
        do {
            try await Task.sleep(for: .seconds(5))
        } catch {
            await recorder.noteCancelled(stage)
            throw error
        }
    }

    // MARK: - Concurrency

    @Test("three loads of 200 ms each finish in about 200 ms, not 600")
    func runsConcurrently() async throws {
        let start = ContinuousClock.now
        try await ParallelModelLoad.load(
            turnDetector: { try await Task.sleep(for: .milliseconds(200)) },
            recogniser: { try await Task.sleep(for: .milliseconds(200)) },
            synthesis: { try await Task.sleep(for: .milliseconds(200)) })
        let elapsed = ContinuousClock.now - start

        #expect(
            elapsed < .milliseconds(450),
            "three 200 ms loads took \(elapsed) — that is the serial sum, not the slowest one")
    }

    // MARK: - The preparation lines

    @Test("each load reports itself ready as it finishes, in completion order")
    func readyLinesFollowCompletion() async throws {
        let recorder = Recorder()

        try await ParallelModelLoad.load(
            turnDetector: { try await Task.sleep(for: .milliseconds(300)) },
            recogniser: { try await Task.sleep(for: .milliseconds(150)) },
            synthesis: {},
            onReady: { await recorder.noteReady($0) })

        #expect(await recorder.readyOrder == [.synthesis, .recogniser, .turnDetector])
    }

    @Test("a load that failed reports no ready line")
    func failedLoadReportsNothing() async {
        let recorder = Recorder()

        _ = try? await ParallelModelLoad.load(
            turnDetector: {},
            recogniser: { throw LoadFailure(stage: "recogniser") },
            synthesis: {},
            onReady: { await recorder.noteReady($0) })

        #expect(
            await !recorder.readyOrder.contains(.recogniser),
            "a recogniser that threw must not leave an 'ASR ready' line behind it")
    }

    // MARK: - Failures keep their serial precedence

    @Test("the turn detector's failure is the one reported, as it was in series")
    func turnDetectorFailureWins() async {
        await #expect(throws: LoadFailure(stage: "turnDetector")) {
            try await ParallelModelLoad.load(
                turnDetector: { throw LoadFailure(stage: "turnDetector") },
                recogniser: { throw LoadFailure(stage: "recogniser") },
                synthesis: { throw LoadFailure(stage: "synthesis") })
        }
    }

    @Test("with the turn detector loaded, the recogniser's failure outranks synthesis's")
    func recogniserFailureOutranksSynthesis() async {
        await #expect(throws: LoadFailure(stage: "recogniser")) {
            try await ParallelModelLoad.load(
                turnDetector: {},
                recogniser: { throw LoadFailure(stage: "recogniser") },
                synthesis: { throw LoadFailure(stage: "synthesis") })
        }
    }

    @Test("one load failing does not turn into a silent success")
    func failureIsNotSwallowed() async {
        await #expect(throws: LoadFailure(stage: "synthesis")) {
            try await ParallelModelLoad.load(
                turnDetector: {},
                recogniser: {},
                synthesis: { throw LoadFailure(stage: "synthesis") })
        }
    }

    // MARK: - Cancellation

    @Test("stopping while loading cancels all three, and the caller sees it")
    func cancellationReachesEveryLoad() async throws {
        let recorder = Recorder()
        let loading = Task {
            try await ParallelModelLoad.load(
                turnDetector: { try await Self.sleepUntilCancelled(.turnDetector, recorder) },
                recogniser: { try await Self.sleepUntilCancelled(.recogniser, recorder) },
                synthesis: { try await Self.sleepUntilCancelled(.synthesis, recorder) })
        }

        // Long enough for all three to have been placed and suspended.
        try await Task.sleep(for: .milliseconds(200))
        loading.cancel()

        await #expect(throws: CancellationError.self) { try await loading.value }
        #expect(await recorder.cancelled == Set(ModelLoadStage.allCases))
    }
}
