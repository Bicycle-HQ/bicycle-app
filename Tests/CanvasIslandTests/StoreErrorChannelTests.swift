import Foundation
import Testing
@testable import Work

/// `storeErrors` is an in-memory, UI-visible list that only ever grew.
///
/// That was fine while a persistence failure was a rare event. It stopped
/// being fine once a permanently broken fact store became a first-class
/// state the design accounts for: that state produces a failure per turn,
/// forever, and every one of them appended a line. Bounding the retry queue
/// while leaving the REPORT of it unbounded just moves the leak.
@MainActor
struct StoreErrorChannelTests {

    private static func coordinator() -> OutcomeCoordinator {
        OutcomeCoordinator(
            tracker: DispatchTracker(),
            store: CanvasStore(directory: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("storeerrors-\(UUID().uuidString)", isDirectory: true)),
            extractor: { _ in .failure(.notPersisted("not used")) },
            facts: nil
        )
    }

    /// The same condition recurring must keep ONE line current rather than
    /// adding a line per occurrence — that is the shape a broken fact store
    /// actually produces.
    @Test("a recurring failure coalesces onto one line instead of one line per occurrence")
    func recurringFailuresCoalesce() {
        let coordinator = Self.coordinator()

        for turn in 0..<500 {
            coordinator.recordStoreError(
                "s1: gave up on the fact-store write for \(turn) turn(s)",
                key: "abandoned:s1"
            )
        }

        #expect(coordinator.storeErrors.count == 1, "one recurring condition is one line")
        let line = try? #require(coordinator.storeErrors.first)
        #expect(line?.contains("499") == true, "the line must carry the LATEST count, not the first")
        #expect(line?.contains("reported 500×") == true, "and say how many times it recurred")
    }

    /// Distinct failures still each get a line, up to a cap — past which
    /// the overflow is summarised rather than either dropped silently or
    /// allowed to grow without end.
    @Test("distinct failures are capped, with the overflow summarised rather than dropped")
    func distinctFailuresAreCappedAndSummarised() {
        let coordinator = Self.coordinator()

        for index in 0..<(OutcomeCoordinator.maxStoreErrors + 250) {
            coordinator.recordStoreError("distinct failure number \(index)")
        }

        #expect(
            coordinator.storeErrors.count <= OutcomeCoordinator.maxStoreErrors + 1,
            "at most the cap plus a single overflow line"
        )
        #expect(
            coordinator.storeErrors.contains { $0.contains("not shown") },
            "the suppressed failures must be counted, not silently discarded"
        )
        #expect(
            coordinator.storeErrors.last?.contains("250") == true,
            "the overflow line must carry the running count of what it stands for"
        )
    }
}
