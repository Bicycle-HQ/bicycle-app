import Foundation
import Testing
@testable import Base
@testable import Work

/// The actual fix's call site, `AppDelegate.applicationShouldTerminate`, lives in the `CanvasMac` executable
/// target, which has no test target of its own and cannot be driven from here.
@MainActor
struct OutcomeCoordinatorDrainTests {

    private static func tempDirectory(_ label: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("outcomedrain-\(label)-\(UUID().uuidString)", isDirectory: true)
    }

    /// A `FactStoreWriting` conformer that blocks the calling thread for a fixed delay before returning —
    /// standing in for a slow or stuck fact-store write, the exact situation `drainFactWork(timeout:)` exists
    /// to survive without hanging application termination.
    private final class SlowFacts: FactStoreWriting, @unchecked Sendable {
        let delay: TimeInterval
        init(delay: TimeInterval) { self.delay = delay }

        func recordDispatched(
            sessionID: String, repoPath: String?, turnID: String, digest: Digest, at: Date
        ) -> FactStorePass.PassResult {
            Thread.sleep(forTimeInterval: delay)
            return FactStorePass.PassResult()
        }

        func recordTyped(
            sessionID: String, repoPath: String?, turnID: String, message: String, at: Date
        ) -> FactStorePass.PassResult {
            Thread.sleep(forTimeInterval: delay)
            return FactStorePass.PassResult()
        }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            forwardJobToRecordMethods(job, completion: completion)
        }
    }

    /// Delivers one real typed Stop event through the watcher and `coordinator.handle`, which schedules
    /// `SlowFacts.recordTyped` onto `factQueue` and returns immediately — mirroring exactly how a real digest
    /// resolution schedules its write in production.
    private func scheduleSlowTypedWrite(
        coordinator: OutcomeCoordinator, workDir: URL, sessionID: String, promptID: String
    ) throws {
        let eventsDir = workDir.appendingPathComponent("events")
        try FileManager.default.createDirectory(at: eventsDir, withIntermediateDirectories: true)
        let payload = StopEventSpoolTests.payload(sessionID, promptID: promptID, extra: "slow write")

        var captured: [StopEvent] = []
        let watcher = StopEventWatcher(directory: eventsDir) { captured.append($0) }
        watcher.start()
        try StopEventSpoolTests.publish(payload, in: eventsDir)
        watcher.drain()

        guard let event = captured.first else {
            Issue.record("the watcher never delivered the published event")
            return
        }
        coordinator.handle(event, promptIDForToken: { _, _, _ in nil })
    }

    @Test("drainFactWork(timeout:) gives up and returns false rather than hanging when pending work outlives the timeout")
    func timesOutWithoutHangingWhenWorkIsSlow() throws {
        let workDir = Self.tempDirectory("timeout")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let coordinator = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: workDir.appendingPathComponent("cards")),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: SlowFacts(delay: 0.5)
        )

        try scheduleSlowTypedWrite(
            coordinator: coordinator, workDir: workDir, sessionID: "s-drain-timeout", promptID: "prompt-drain-1"
        )

        // The write scheduled above takes ~0.5s. A 0.05s timeout must give up long before that and return
        // false — this is the "must not block termination indefinitely" half of the fix.
        let start = Date()
        let drained = coordinator.drainFactWork(timeout: 0.05)
        let elapsed = Date().timeIntervalSince(start)

        #expect(!drained, "expected the bounded drain to time out while the write was still running")
        #expect(elapsed < 0.4, "the bounded drain must not block anywhere near as long as the slow write takes")

        // Let the still-running write actually finish before this test's temp directory is removed out from under it.
        coordinator.drainFactWork()
    }

    @Test("drainFactWork(timeout:) returns true once pending work actually finishes inside the timeout")
    func succeedsWhenWorkFinishesBeforeTheTimeout() throws {
        let workDir = Self.tempDirectory("success")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let coordinator = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: workDir.appendingPathComponent("cards")),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: SlowFacts(delay: 0.05)
        )

        try scheduleSlowTypedWrite(
            coordinator: coordinator, workDir: workDir, sessionID: "s-drain-success", promptID: "prompt-drain-2"
        )

        // This is the "the write must actually be given a chance to land" half of the fix: a generous timeout
        // must observe completion and report true, not just always report false/true unconditionally.
        let drained = coordinator.drainFactWork(timeout: 2.0)
        #expect(drained, "expected the bounded drain to observe the write finishing well within 2s")
    }

    /// A writer that returns at once and completes later, the way `WorkingMemoryPass` does.
    private final class AsyncFacts: FactStoreDraining, @unchecked Sendable {
        let delay: TimeInterval
        private let group = DispatchGroup()
        init(delay: TimeInterval) { self.delay = delay }

        func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                              at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
        func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                         at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }

        func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
            group.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [group] in
                completion(.saved)
                group.leave()
            }
        }

        func drain(timeout: TimeInterval) -> Bool {
            group.wait(timeout: .now() + timeout) == .success
        }
    }

    @Test("drainFactWork(timeout:) also waits for a writer that completes after it returns, within the same timeout")
    func waitsForAnAsynchronousWriter() throws {
        let workDir = Self.tempDirectory("async")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: workDir) }

        let coordinator = OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: workDir.appendingPathComponent("cards")),
            extractor: { _ in .failure(.binaryNotFound) },
            facts: AsyncFacts(delay: 0.5)
        )
        try scheduleSlowTypedWrite(
            coordinator: coordinator, workDir: workDir, sessionID: "s-drain-async", promptID: "prompt-drain-3"
        )

        let start = Date()
        #expect(!coordinator.drainFactWork(timeout: 0.1),
                "the queue is empty at once, but the writer's run is still out")
        #expect(Date().timeIntervalSince(start) < 0.4)

        #expect(coordinator.drainFactWork(timeout: 3.0))
        #expect(Date().timeIntervalSince(start) >= 0.45, "a true drain means the writer's run had finished")
    }
}
