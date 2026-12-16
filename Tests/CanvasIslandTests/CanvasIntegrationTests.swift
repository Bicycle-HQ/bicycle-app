import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Stage

// VOI-27 phase C, task E2 — stage 1's acceptance test, no UI. Every
// component below is real: `CanvasDocument` (A2) applies writes with
// optimistic concurrency, `DeltaCoalescer` (C1) batches the user's edit,
// `DeltaNarrator` (E1) turns the batch into one clause, `CanvasReplay` (B2)
// reconstructs state from the journal, and `SignalLedger` (B3) records and
// queries a comprehension signal. The one thing NOT exercised is the real
// `Journal` (SQLite via GRDB, `JournalKit`) — see `InMemoryJournal`'s own
// doc comment for why, and why that is not the same thing as a mock.
//
// This is the one-act invariant stage 1 closes on: one user action produces
// a revision, a signal, a journal entry, a replay that reconstructs it, and
// a narrated delta — all from the same sequence of events, none of it faked.

/// A minimal, purely in-memory implementation of the append/read contract
/// `SignalLedger` (`SignalEventStore`) and `CanvasReplay` need from a
/// journal — built directly on `CanvasCore`'s own `JournalEvent` type.
///
/// The `CanvasCore` test targets deliberately do not depend on `JournalKit`:
/// `Package.swift` links `JournalKit` against GRDB and says explicitly that
/// `CanvasCore`'s test graph must stay SQLite-free ("which the `CanvasCore`
/// test targets cannot provide without importing GRDB into `CanvasCore`'s
/// test graph").
/// The real `Journal.inMemory()` — same append-assigns-an-id,
/// events-come-back-oldest-first contract — is exercised end to end in
/// `Tests/JournalKitTests/JournalCanvasReplayTests.swift`; this suite proves
/// the SAME contract without crossing that boundary.
///
/// Not a mock: there is no canned answer anywhere below. `append` really
/// appends, in a real array, under a real lock; `events(sessionID:)` and
/// `events(boardID:)` really filter and really return what was appended, in
/// append order — the actual behaviour `SignalLedger` and `CanvasReplay`
/// depend on, not a stand-in for it.
private final class InMemoryJournal: SignalEventStore, @unchecked Sendable {
    private let lock = NSLock()
    private var rows: [JournalEvent] = []
    private var nextID: Int64 = 1

    @discardableResult
    func append(_ event: JournalEvent) throws -> JournalEvent {
        lock.lock(); defer { lock.unlock() }
        var recorded = event
        recorded.id = nextID
        nextID += 1
        rows.append(recorded)
        return recorded
    }

    func events(sessionID: String) throws -> [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return rows.filter { $0.sessionID == sessionID }
    }

    func events(boardID: UUID) throws -> [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return rows.filter { $0.boardID == boardID }
    }

    /// VOI-54's cross-board read, the same contract `Journal.signals` keeps:
    /// one repository's comprehension signals of one anchor kind, newest
    /// first, at most `limit` of them. Really filters, like everything above.
    func signals(anchorKind: String, repoPath: String, limit: Int) throws -> [JournalEvent] {
        lock.lock(); defer { lock.unlock() }
        return Array(rows.reversed().filter { event in
            guard case let .comprehensionSignal(kind, _, _, _, path) = event.kind else { return false }
            return kind == anchorKind && path == repoPath
        }.prefix(limit))
    }
}

/// A `DeltaCoalescerClock` driven by hand — the same idiom
/// `DeltaCoalescerTests.ManualClock` uses (VOI-30: sleep/wall-clock timing
/// tests are this codebase's worst flake class), reproduced here rather
/// than shared because that type is `private` to its own file.
private final class ManualClock: DeltaCoalescerClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: TimeInterval = 0
    private var pending: (deadline: TimeInterval, action: @Sendable () async -> Void)?

    private func read() -> TimeInterval {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    private func store(deadline: TimeInterval, action: @escaping @Sendable () async -> Void) {
        lock.lock(); defer { lock.unlock() }
        pending = (deadline, action)
    }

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

    @discardableResult
    func advance(_ seconds: TimeInterval) async -> Bool {
        guard let firing = tick(by: seconds) else { return false }
        await firing()
        return true
    }
}

/// Collects every batch `DeltaCoalescer` delivers, in delivery order —
/// same shape as `DeltaCoalescerTests.Recorder`.
private final class FlushRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var flushes: [[CanvasObject]] = []

    func record(_ batch: [DeltaCoalescer.Delta]) {
        lock.lock(); flushes.append(batch.map(\.object)); lock.unlock()
    }
}

@Suite("Canvas integration — the one-act invariant (VOI-27 E2)")
struct CanvasIntegrationTests {

    @Test("one user action produces a revision, a signal, a journal entry, a replay, and a narrated delta")
    func oneActInvariant() async throws {
        let sessionID = "sess-integration-1"
        let boardID = UUID()
        let nodeID = "node-login-flow"
        let jsonEncoder = JSONEncoder()

        func payload(for object: CanvasObject) throws -> CanvasEventPayload {
            let data = try jsonEncoder.encode(object)
            return CanvasEventPayload(
                objectID: object.id,
                objectJSON: String(data: data, encoding: .utf8)!,
                revision: object.revision,
                author: object.author.rawValue
            )
        }

        // 1. A fresh in-memory journal and a fresh document.
        let journal = InMemoryJournal()
        var document = CanvasDocument()

        // 2. MODEL writes a node.
        let initialFrame = BoardRect(x: 100, y: 100, width: 120, height: 60)
        let modelDraft = CanvasObject(
            id: nodeID, kind: .node, frame: initialFrame, label: "Login Flow", author: .model
        )
        let createWrite = CanvasWrite(op: .create(modelDraft), baseRevision: nil, author: .model)
        guard case let .applied(createdRevision) = document.apply(createWrite) else {
            Issue.record("expected the model's create to apply"); return
        }
        #expect(createdRevision == 0)
        guard let createdObject = document[nodeID] else {
            Issue.record("expected the created object to be stored"); return
        }
        #expect(createdObject.author == .model)

        try journal.append(JournalEvent(
            sessionID: sessionID, boardID: boardID,
            kind: .canvasObjectCreated(try payload(for: createdObject))
        ))

        // 3. USER "drags" it: an update at the correct baseRevision.
        let draggedFrame = BoardRect(x: 260, y: 100, width: 120, height: 60)
        var userDraft = createdObject
        userDraft.frame = draggedFrame
        let dragWrite = CanvasWrite(op: .update(userDraft), baseRevision: createdObject.revision, author: .user)
        guard case let .applied(draggedRevision) = document.apply(dragWrite) else {
            Issue.record("expected the user's drag to apply"); return
        }
        #expect(draggedRevision == createdObject.revision + 1)
        guard let draggedObject = document[nodeID] else {
            Issue.record("expected the dragged object to be stored"); return
        }
        #expect(draggedObject.author == .user)
        #expect(draggedObject.frame == draggedFrame)

        try journal.append(JournalEvent(
            sessionID: sessionID, boardID: boardID,
            kind: .canvasObjectUpdated(try payload(for: draggedObject))
        ))

        let topicAnchor = Anchor.topic("login-flow-node")
        let ledger = SignalLedger(store: journal)
        try ledger.record(
            .corrected(what: "moved the login node to the correct position"),
            anchor: topicAnchor, boardID: boardID
        )

        // 4. A STALE model write (still believing revision 0) is rejected
        // and handed the current object.
        let staleWrite = CanvasWrite(op: .update(createdObject), baseRevision: createdObject.revision, author: .model)
        let staleResult = document.apply(staleWrite)
        guard case let .stale(currentAfterStaleWrite) = staleResult else {
            Issue.record("expected the stale model write to be rejected"); return
        }
        #expect(currentAfterStaleWrite.id == nodeID)
        #expect(currentAfterStaleWrite.revision == draggedObject.revision)
        #expect(currentAfterStaleWrite.frame == draggedFrame)
        // Rejected — the document must still hold the user's drag, untouched.
        #expect(document[nodeID]?.frame == draggedFrame)

        // 5. The user's change through DeltaCoalescer (manual clock), one
        // flush, narrated to the exact sentence.
        let clock = ManualClock()
        let recorder = FlushRecorder()
        let coalescer = DeltaCoalescer(clock: clock, sink: { recorder.record($0) })

        await coalescer.ingest(draggedObject)
        await clock.advance(DeltaCoalescer.quietWindow + 0.01)

        #expect(recorder.flushes.count == 1)
        #expect(recorder.flushes[0].count == 1)
        let flushedObject = try #require(recorder.flushes[0].first)

        let narrated = DeltaNarrator.narrate(before: createdObject, after: flushedObject)
        #expect(narrated == "user moved the Login Flow node")

        // 6. Replay the journal and assert the reconstructed object matches
        // the document's live state exactly.
        let replayedEvents = try journal.events(sessionID: sessionID)
        let replay = CanvasReplay.state(from: replayedEvents)
        #expect(replay.skipped == 0)
        let replayedObject = try #require(replay.objects[nodeID])
        let liveObject = try #require(document[nodeID])
        #expect(replayedObject.id == liveObject.id)
        #expect(replayedObject.revision == liveObject.revision)
        #expect(replayedObject.frame == liveObject.frame)

        // 7. Query SignalLedger by the topic anchor and get the corrected
        // signal back.
        let signals = try ledger.signals(anchor: topicAnchor, boardID: boardID)
        let correctedSignal = signals.first { recorded in
            if case .known(.corrected) = recorded.outcome { return true }
            return false
        }
        let corrected = try #require(correctedSignal)
        guard case let .known(.corrected(what)) = corrected.outcome else {
            Issue.record("expected a known .corrected signal"); return
        }
        #expect(what == "moved the login node to the correct position")
        #expect(corrected.anchor == topicAnchor)
        #expect(corrected.boardID == boardID)
    }
}
