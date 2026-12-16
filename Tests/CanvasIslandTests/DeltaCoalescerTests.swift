import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-27 phase C, task C1 — `DeltaCoalescer`.
//
// Every test here drives time through `ManualClock`, never the wall clock:
// VOI-30 is this codebase's worst flake class (`waitUntil`/sleep-based timing
// tests under load), and a coalescer whose whole job is "wait 600 ms of
// quiet" is exactly the shape of test that flake class eats alive. There is
// no `Task.sleep` and no real pause anywhere below — `ManualClock.advance`
// moves time and fires the pending flush synchronously, in the calling
// task, when (and only when) the advance crosses the scheduled deadline.

// MARK: - Fakes

/// A `DeltaCoalescerClock` a test drives by hand. Mirrors
/// `InterruptionControllerTests.TestClock`'s `advance`-a-fixed-amount shape,
/// extended with the one thing this suite additionally needs: actually
/// invoking the scheduled callback when the advance crosses its deadline.
/// `DeltaCoalescer`'s trailing flush must fire with no further ingest
/// driving it, so unlike `TestClock` (which a caller re-reads on its own
/// next event) this clock has to carry the pending callback itself.
private final class ManualClock: DeltaCoalescerClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 0
    private var pending: (deadline: TimeInterval, action: @Sendable () async -> Void)?

    // `NSLock.lock()/unlock()` are "unavailable from asynchronous contexts"
    // when called directly inside an `async` function body — every actual
    // lock/unlock pair below lives in one of these plain synchronous
    // helpers instead, called FROM the async API surface rather than
    // written inline in it.

    private func read() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    private func store(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) {
        lock.lock(); defer { lock.unlock() }
        pending = (deadline, action)
    }

    /// Advances `current` by `seconds` and, if that crosses the pending
    /// deadline, takes and clears it — returning the callback to fire, if
    /// any, so the caller can `await` it OUTSIDE the lock.
    private func tick(by seconds: TimeInterval) -> (@Sendable () async -> Void)? {
        lock.lock(); defer { lock.unlock() }
        current += seconds
        guard let p = pending, current >= p.deadline else { return nil }
        pending = nil
        return p.action
    }

    func now() async -> TimeInterval { read() }

    func scheduleFlush(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) async {
        store(deadline: deadline, action: action)
    }

    /// Advances time by `seconds`. If doing so reaches or passes whatever
    /// deadline is currently pending, fires it — deterministically, before
    /// this call returns, with no real waiting anywhere.
    @discardableResult
    func advance(_ seconds: TimeInterval) async -> Bool {
        guard let firing = tick(by: seconds) else { return false }
        await firing()
        return true
    }
}

/// Collects every batch `DeltaCoalescer` delivers, in delivery order.
/// `DeltaCoalescer.Sink` is a synchronous `@Sendable` closure invoked from
/// inside the actor before `flushNow`/`ingest` returns to the caller — so by
/// the time a test's `await` resumes, whatever this recorded is already
/// final; no polling, no `Task`, no race.
private final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var flushes: [[CanvasObject]] = []
    /// The same batches, undegraded — a tombstone is only distinguishable
    /// here, since `flushes` flattens every delta to its object.
    private(set) var deltas: [[DeltaCoalescer.Delta]] = []

    func record(_ batch: [DeltaCoalescer.Delta]) {
        lock.lock(); flushes.append(batch.map(\.object)); deltas.append(batch); lock.unlock()
    }
}

private func makeObject(id: String, author: CanvasObject.Author, x: Double) -> CanvasObject {
    CanvasObject(
        id: id,
        kind: .node,
        frame: BoardRect(x: x, y: 0, width: 10, height: 10),
        author: author
    )
}

// MARK: - Tests

@Suite("DeltaCoalescer")
struct DeltaCoalescerTests {

    @Test("five drags on one object within 400 ms collapse to one flush carrying only the final snapshot")
    func fiveDragsCollapseToOneFlush() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        for i in 1...5 {
            await coalescer.ingest(makeObject(id: "n1", author: .user, x: Double(i * 10)))
            await clock.advance(0.08) // 5 drags spread across 400 ms total
        }

        #expect(recorder.flushes.isEmpty, "must still be inside the trailing quiet window")

        await clock.advance(DeltaCoalescer.quietWindow) // clears the last-ingest deadline

        #expect(recorder.flushes.count == 1)
        #expect(recorder.flushes[0].count == 1, "five updates to one id must merge to one snapshot")
        #expect(recorder.flushes[0][0].frame.origin.x == 50, "the merged snapshot must be the FINAL drag, not an intermediate one")
    }

    @Test("two objects interleaved deliver as one flush, two snapshots, in first-touch order")
    func twoObjectsInterleavedPreserveOrder() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(makeObject(id: "b", author: .user, x: 1)) // "b" touched first
        await clock.advance(0.05)
        await coalescer.ingest(makeObject(id: "a", author: .user, x: 2)) // "a" touched second
        await clock.advance(0.05)
        await coalescer.ingest(makeObject(id: "b", author: .user, x: 3)) // update "b" again
        await clock.advance(0.05)
        await coalescer.ingest(makeObject(id: "a", author: .user, x: 4)) // update "a" again

        await clock.advance(DeltaCoalescer.quietWindow + 0.01)

        #expect(recorder.flushes.count == 1)
        let batch = recorder.flushes[0]
        #expect(batch.map(\.id) == ["b", "a"], "order must be first-touch, not last-updated")
        #expect(batch.map { $0.frame.origin.x } == [3, 4], "each snapshot must be the latest for its id")
    }

    @Test("a model-authored ingest is filtered before it can join a batch or arm the window")
    func modelAuthoredIngestNeverFlushes() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(makeObject(id: "m1", author: .model, x: 1))
        await clock.advance(DeltaCoalescer.quietWindow + 1)

        #expect(recorder.flushes.isEmpty, "a model-authored change must never reach the sink")

        // Positive control: nothing pending either, confirming the ingest
        // above was truly dropped rather than merely not-yet-flushed.
        let delivered = await coalescer.flushNow(reason: .turnBoundary)
        #expect(delivered.isEmpty)
        #expect(recorder.flushes.isEmpty)
    }

    @Test("an ingest at t=500ms resets the quiet window: the flush lands at t=1100ms, not t=600ms")
    func quietWindowResetsOnEveryIngest() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(makeObject(id: "n1", author: .user, x: 1)) // t=0ms, deadline=600ms
        await clock.advance(0.5) // t=500ms — inside the original window
        await coalescer.ingest(makeObject(id: "n1", author: .user, x: 2)) // resets: deadline=1100ms

        await clock.advance(0.1) // t=600ms total — the SUPERSEDED deadline
        #expect(recorder.flushes.isEmpty, "the original 600ms deadline must not fire once superseded")

        await clock.advance(0.5) // t=1100ms total — the NEW deadline
        #expect(recorder.flushes.count == 1)
        #expect(recorder.flushes[0][0].frame.origin.x == 2)
    }

    @Test("flushNow mid-window delivers immediately, and the next batch gets its own fresh window")
    func flushNowMidWindowDeliversImmediatelyAndResets() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(makeObject(id: "n1", author: .user, x: 1)) // t=0ms, deadline=600ms
        await clock.advance(0.1) // t=100ms — well inside the window

        let delivered = await coalescer.flushNow(reason: .turnBoundary)
        #expect(delivered.count == 1, "flushNow must deliver immediately, without waiting for quiet")
        #expect(recorder.flushes.count == 1)

        // A fresh ingest after the flush must start its OWN 600ms window
        // from t=100ms (deadline 700ms), not inherit anything left over
        // from the pre-flush window (which pointed at 600ms).
        await coalescer.ingest(makeObject(id: "n2", author: .user, x: 9)) // t=100ms
        await clock.advance(0.5) // t=600ms total — the OLD, superseded deadline
        #expect(recorder.flushes.count == 1, "n2's own window must not have elapsed yet")

        await clock.advance(0.2) // t=800ms total — past n2's real 700ms deadline
        #expect(recorder.flushes.count == 2)
        #expect(recorder.flushes[1].map(\.id) == ["n2"])
    }

    @Test("a deletion rides the same batch as a move and arrives as a tombstone, in first-touch order")
    func deletionCarriesATombstone() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(makeObject(id: "moved", author: .user, x: 7))
        await coalescer.ingestDeletion(makeObject(id: "gone", author: .user, x: 1))
        await clock.advance(DeltaCoalescer.quietWindow + 0.01)

        #expect(recorder.deltas.count == 1)
        let batch = try #require(recorder.deltas.first)
        #expect(batch.map(\.id) == ["moved", "gone"], "a tombstone takes its place in first-touch order")
        #expect(batch[0] == .changed(makeObject(id: "moved", author: .user, x: 7)))
        guard case .deleted = batch[1] else {
            Issue.record("the erased object must arrive as a tombstone, not as a change"); return
        }
    }

    @Test("a deletion of a model-drawn object still narrates — the person did the deleting")
    func deletionOfAModelObjectIsNotFiltered() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingestDeletion(makeObject(id: "m1", author: .model, x: 1))
        await clock.advance(DeltaCoalescer.quietWindow + 0.01)

        #expect(recorder.deltas.count == 1)
        #expect(recorder.deltas[0][0] == .deleted(makeObject(id: "m1", author: .user, x: 1)),
                "the tombstone is attributed to the user, who is the one who erased it")
    }

    @Test("an empty flushNow delivers nothing")
    func emptyFlushNowDeliversNothing() async throws {
        let clock = ManualClock()
        let recorder = Recorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        let delivered = await coalescer.flushNow(reason: .bargeIn)
        #expect(delivered.isEmpty)
        #expect(recorder.flushes.isEmpty, "the sink must not be invoked with an empty batch")
    }
}
