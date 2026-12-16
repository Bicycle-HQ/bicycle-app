import Foundation
import Testing

@testable import Base
@testable import Work

/// Records the SCOPE of every dispatch write, in order. The scope is the
/// whole point of these two tests: which conversation a dispatch's start and
/// its close were written into.
private final class ScopeSpyLedger: DispatchLedger, @unchecked Sendable {
    private let lock = NSLock()
    private var _scopes: [ConversationScope] = []
    var scopes: [ConversationScope] { lock.lock(); defer { lock.unlock() }; return _scopes }
    private func note(_ scope: ConversationScope) { lock.lock(); _scopes.append(scope); lock.unlock() }

    func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws { note(scope) }
    func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID, promptID: String, window: TurnWindow) throws { note(scope) }
    func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws { note(scope) }
    func openDispatches() throws -> [String: [PendingDispatch]] { [:] }
}

/// Completion correlation. These guard the dangerous failure mode: not an
/// error, but a confident report that work finished when it never ran.
@Suite(.serialized)
struct DispatchTrackerTests {

    static func stop(_ sessionID: String, promptID: String) -> StopEvent {
        StopEvent(sessionID: sessionID, cwd: "/tmp", transcriptPath: "/tmp/t.jsonl",
                  promptID: promptID, receivedAt: Date())
    }

    /// Stands in for the transcript lookup: dispatch token -> its turn's promptId.
    static func turns(_ map: [String: String]) -> (String, String, UInt64) -> String? {
        { _, token, _ in map[token] }
    }

    @Test("a Stop from a turn already running does not complete a new brief")
    func busySessionDoesNotFalselyComplete() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "add a rate limiter", token: "T" + "add a rate limiter", transcriptOffset: 100)

        // The pre-existing turn finishes. Its prompt id is not ours.
        let event = Self.stop("s1", promptID: "turn-ALREADY-RUNNING")
        let finished = tracker.complete(event, promptIDForToken: Self.turns(["Tadd a rate limiter": "turn-OURS"]))

        #expect(finished == nil)
        #expect(tracker.isAwaiting("s1"))
    }

    /// The ordering the previous text-matching rule got wrong: the injected
    /// turn is already recorded in the transcript when an OLDER turn finishes.
    /// Text presence would say "complete"; turn identity says otherwise.
    @Test("an older turn finishing after our brief is recorded does not complete it")
    func recordedButNotRunIsNotComplete() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "the new brief", token: "T" + "the new brief", transcriptOffset: 100)

        // Our brief IS in the transcript already (turn-OURS), but the Stop that
        // arrives belongs to the turn that was running before we dispatched.
        let lookup = Self.turns(["Tthe new brief": "turn-OURS"])
        let finished = tracker.complete(Self.stop("s1", promptID: "turn-EARLIER"), promptIDForToken: lookup)

        #expect(finished == nil, "text was present but the turn had not run")
        #expect(tracker.isAwaiting("s1"))

        // Now our turn actually finishes.
        let ours = tracker.complete(Self.stop("s1", promptID: "turn-OURS"), promptIDForToken: lookup)
        #expect(ours?.brief == "the new brief")
    }

    @Test("the brief completes when its own turn id finishes")
    func completesOnTurnIdentity() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "add a rate limiter", token: "T" + "add a rate limiter", transcriptOffset: 100)
        let finished = tracker.complete(Self.stop("s1", promptID: "turn-A"),
                                        promptIDForToken: Self.turns(["Tadd a rate limiter": "turn-A"]))
        #expect(finished?.brief == "add a rate limiter")
        #expect(!tracker.isAwaiting("s1"))
    }

    @Test("multiple briefs to one session are tracked separately, not overwritten")
    func multipleDispatchesAreQueued() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "first task", token: "T" + "first task", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "second task", token: "T" + "second task", transcriptOffset: 50)
        #expect(tracker.pendingCount(for: "s1") == 2)

        let lookup = Self.turns(["Tfirst task": "turn-1", "Tsecond task": "turn-2"])
        let one = tracker.complete(Self.stop("s1", promptID: "turn-1"), promptIDForToken: lookup)
        #expect(one?.brief == "first task")
        #expect(tracker.pendingCount(for: "s1") == 1)

        let two = tracker.complete(Self.stop("s1", promptID: "turn-2"), promptIDForToken: lookup)
        #expect(two?.brief == "second task")
        #expect(!tracker.isAwaiting("s1"))
    }

    @Test("completing a later turn also retires the earlier ones it followed")
    func outOfOrderCompletionRetiresPredecessors() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "first", token: "T" + "first", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "second", token: "T" + "second", transcriptOffset: 10)

        let lookup = Self.turns(["Tfirst": "turn-1", "Tsecond": "turn-2"])
        let second = tracker.complete(Self.stop("s1", promptID: "turn-2"), promptIDForToken: lookup)
        #expect(second?.brief == "second")
        #expect(!tracker.isAwaiting("s1"), "the earlier brief must not be left dangling")
    }

    @Test("a Stop with no prompt id never completes anything")
    func missingPromptIDIsNotEvidence() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "ours", token: "T" + "ours", transcriptOffset: 0)
        #expect(tracker.complete(Self.stop("s1", promptID: ""),
                                 promptIDForToken: Self.turns(["Tours": "turn-A"])) == nil)
        #expect(tracker.isAwaiting("s1"))
    }

    @Test("a Stop for a different session never completes ours")
    func wrongSessionIsIgnored() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "ours", token: "T" + "ours", transcriptOffset: 0)
        #expect(tracker.complete(Self.stop("s2", promptID: "turn-A"),
                                 promptIDForToken: Self.turns(["Tours": "turn-A"])) == nil)
        #expect(tracker.isAwaiting("s1"))
    }

    @Test("an unrecorded turn keeps the brief pending rather than completing it")
    func unknownTurnIsNotEvidence() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "ours", token: "T" + "ours", transcriptOffset: 0)
        #expect(tracker.complete(Self.stop("s1", promptID: "turn-A"),
                                 promptIDForToken: Self.turns([:])) == nil)
        #expect(tracker.isAwaiting("s1"), "absence of evidence is not evidence of completion")
    }

    @Test("turning detection off clears everything and reports how much")
    func clearAllReportsCount() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "a", token: "T" + "a", transcriptOffset: 0)
        tracker.record(sessionID: "s2", brief: "b", token: "T" + "b", transcriptOffset: 0)
        #expect(tracker.clearAll() == 2)
        #expect(tracker.totalPending == 0)
    }

    @Test("an event arriving before the transcript records the turn is retried, not dropped")
    func earlyEventIsRetriedNotDropped() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "the brief", token: "T" + "the brief", transcriptOffset: 0)

        // The Stop event arrives first; the transcript has not caught up, so
        // the turn id cannot be resolved yet.
        let notYet = Self.turns([:])
        #expect(tracker.offer(Self.stop("s1", promptID: "turn-A"), promptIDForToken: notYet) == nil)
        #expect(tracker.unmatchedCount == 1, "the only Stop event was thrown away")
        #expect(tracker.isAwaiting("s1"))

        // The transcript catches up. The retained event now correlates.
        let now = Self.turns(["Tthe brief": "turn-A"])
        let completed = tracker.retryUnmatched(promptIDForToken: now)
        #expect(completed.count == 1)
        #expect(completed.first?.dispatch.brief == "the brief")
        #expect(!tracker.isAwaiting("s1"))
        #expect(tracker.unmatchedCount == 0)
    }

    /// `offer`/`complete`/`retryUnmatched` return a `Correlation`, not just the
    /// matched dispatch — a caller needs the `StopEvent` too (transcriptPath,
    /// promptID, transcriptEndOffset) to build a `TurnWindow`. This guards
    /// against a Correlation that silently drops or substitutes that event.
    @Test("the Correlation returned by retryUnmatched carries the same event that was offered")
    func correlationCarriesTheOfferedEvent() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "the brief", token: "T" + "the brief", transcriptOffset: 0)

        let event = Self.stop("s1", promptID: "turn-A")
        // The transcript has not caught up yet, so this only buffers the event.
        #expect(tracker.offer(event, promptIDForToken: Self.turns([:])) == nil)

        let completed = tracker.retryUnmatched(promptIDForToken: Self.turns(["Tthe brief": "turn-A"]))
        #expect(completed.count == 1)
        #expect(completed.first?.event.transcriptPath == event.transcriptPath)
        #expect(completed.first?.event.promptID == event.promptID)
        #expect(completed.first?.dispatch.brief == "the brief")
    }

    @Test("retained events expire instead of accumulating forever")
    func unmatchedEventsExpire() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "brief", token: "T" + "brief", transcriptOffset: 0)
        _ = tracker.offer(Self.stop("s1", promptID: "turn-A"), promptIDForToken: Self.turns([:]))
        #expect(tracker.unmatchedCount == 1)

        let later = Date().addingTimeInterval(DispatchTracker.unmatchedRetryWindow + 1)
        let completed = tracker.retryUnmatched(now: later, promptIDForToken: Self.turns([:]))
        #expect(completed.isEmpty)
        #expect(tracker.unmatchedCount == 0, "expired events must not be kept forever")
    }

    @Test("events for sessions with nothing pending are not retained")
    func irrelevantEventsAreNotBuffered() {
        let tracker = DispatchTracker()
        #expect(tracker.offer(Self.stop("s-nobody", promptID: "turn-A"),
                              promptIDForToken: Self.turns([:])) == nil)
        #expect(tracker.unmatchedCount == 0, "buffered an event nothing was waiting for")
    }

    @Test("the retry buffer is bounded")
    func retryBufferIsBounded() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "brief", token: "T" + "brief", transcriptOffset: 0)
        for i in 0..<(DispatchTracker.maxUnmatched + 50) {
            _ = tracker.offer(Self.stop("s1", promptID: "turn-\(i)"), promptIDForToken: Self.turns([:]))
        }
        #expect(tracker.unmatchedCount <= DispatchTracker.maxUnmatched)
    }

    @Test("a withdrawn provisional record leaves nothing pending")
    func withdrawRemovesProvisionalRecord() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "will fail to send", token: "T" + "will fail to send", transcriptOffset: 0)
        #expect(tracker.isAwaiting("s1"))
        tracker.withdraw(sessionID: "s1", token: "T" + "will fail to send")
        #expect(!tracker.isAwaiting("s1"), "a failed send must not leave a spinner")
    }

    @Test("withdraw removes only one of several identical briefs")
    func withdrawRemovesOnlyOne() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "same text", token: "T" + "same text", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "same text", token: "T" + "same text", transcriptOffset: 10)
        tracker.withdraw(sessionID: "s1", token: "T" + "same text")
        #expect(tracker.pendingCount(for: "s1") == 1)
    }

    @Test("a Stop arriving immediately after send is retained, not dropped")
    func stopImmediatelyAfterSendIsRetained() {
        let tracker = DispatchTracker()
        // The provisional record exists before the send completes, so even the
        // fastest possible Stop finds something waiting.
        tracker.record(sessionID: "s1", brief: "quick task", token: "T" + "quick task", transcriptOffset: 0)

        // Transcript has not caught up yet.
        #expect(tracker.offer(Self.stop("s1", promptID: "turn-A"),
                              promptIDForToken: Self.turns([:])) == nil)
        #expect(tracker.unmatchedCount == 1, "the fast Stop was discarded")

        let done = tracker.retryUnmatched(promptIDForToken: Self.turns(["Tquick task": "turn-A"]))
        #expect(done.count == 1)
    }

    @Test("a dispatch that never correlates is retired and reported, not left spinning")
    func pendingExpires() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "lost brief", token: "T" + "lost brief", transcriptOffset: 0,
                       at: Date().addingTimeInterval(-(DispatchTracker.pendingExpiry + 60)))
        tracker.record(sessionID: "s1", brief: "recent brief", token: "T" + "recent brief", transcriptOffset: 0)

        let expired = tracker.expirePending()
        #expect(expired.count == 1)
        #expect(expired.first?.brief == "lost brief")
        #expect(tracker.pendingCount(for: "s1") == 1, "the recent one must survive")
    }

    @Test("expiry leaves nothing awaiting for a session it emptied")
    func expiryClearsSessionEntirely() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "old", token: "T" + "old", transcriptOffset: 0,
                       at: Date().addingTimeInterval(-(DispatchTracker.pendingExpiry + 1)))
        _ = tracker.expirePending()
        #expect(!tracker.isAwaiting("s1"))
        #expect(tracker.totalPending == 0)
    }

    // MARK: - The open/close seam (VOI-71 lane 1 activity feed)

    /// The two callbacks exist so something outside the tracker can follow a
    /// dispatch's whole life without the tracker knowing what that something
    /// is. It knows about briefs and tokens; it must not learn about
    /// transcripts, timers or panes.
    @Test("recording a dispatch announces it")
    func recordAnnouncesTheDispatch() {
        let tracker = DispatchTracker()
        var opened: [(String, PendingDispatch)] = []
        tracker.onRecorded = { opened.append(($0, $1)) }

        tracker.record(sessionID: "s1", brief: "add a rate limiter", token: "T1", transcriptOffset: 42)

        #expect(opened.count == 1)
        #expect(opened.first?.0 == "s1")
        #expect(opened.first?.1.token == "T1")
        #expect(opened.first?.1.transcriptOffset == 42)
    }

    @Test("a withdrawn send closes the dispatch it provisionally opened")
    func withdrawCloses() {
        let tracker = DispatchTracker()
        var closed: [String] = []
        tracker.record(sessionID: "s1", brief: "b", token: "T1", transcriptOffset: 0)
        tracker.onClosed = { _, token in closed.append(token) }

        tracker.withdraw(sessionID: "s1", token: "T1")
        #expect(closed == ["T1"])
    }

    @Test("correlation closes the dispatch it finished, and everything it superseded")
    func completionCloses() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "first", token: "T1", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "second", token: "T2", transcriptOffset: 0)
        var closed: [String] = []
        tracker.onClosed = { _, token in closed.append(token) }

        // T2's turn finishes; T1 was injected earlier and is therefore done
        // too, so both feeds must stop — a feed left running would keep
        // narrating whatever the session does next.
        _ = tracker.complete(Self.stop("s1", promptID: "turn-B"),
                             promptIDForToken: Self.turns(["T2": "turn-B"]))
        #expect(closed == ["T1", "T2"])
    }

    @Test("expiry closes the dispatch it gave up on")
    func expiryCloses() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "lost", token: "T1", transcriptOffset: 0,
                       at: Date().addingTimeInterval(-(DispatchTracker.pendingExpiry + 1)))
        var closed: [String] = []
        tracker.onClosed = { _, token in closed.append(token) }

        _ = tracker.expirePending()
        #expect(closed == ["T1"])
    }

    @Test("turning detection off closes every open dispatch")
    func clearAllCloses() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "a", token: "T1", transcriptOffset: 0)
        var closed: [String] = []
        tracker.onClosed = { _, token in closed.append(token) }

        _ = tracker.clearAll()
        #expect(closed == ["T1"])
    }

    // MARK: - The board a dispatch belongs to

    /// A dispatch that came from a board must be written into the board's
    /// scope at BOTH ends, or its start and its close land in two different
    /// conversations and neither transcript reads as one thing happening.
    @Test("every ledger write for a board's dispatch carries the board, open and close")
    func boardTravelsToTheLedger() {
        let ledger = ScopeSpyLedger()
        let tracker = DispatchTracker(ledger: ledger)
        let board = UUID()

        tracker.record(sessionID: "s1", boardID: board, brief: "b", token: "T1", transcriptOffset: 0)
        tracker.withdraw(sessionID: "s1", token: "T1")

        #expect(ledger.scopes == [.board(id: board, sessionID: "s1"),
                                  .board(id: board, sessionID: "s1")])
    }

    /// The socket path into a session nobody made a board for. A scope is not
    /// optional here — `.session` IS the answer, and inventing a board would
    /// hide the dispatch from the only transcript that can show it.
    @Test("a dispatch with no board is written into the session's own scope")
    func boardlessStaysASession() {
        let ledger = ScopeSpyLedger()
        let tracker = DispatchTracker(ledger: ledger)

        tracker.record(sessionID: "s1", brief: "b", token: "T1", transcriptOffset: 0)
        _ = tracker.expirePending(now: Date().addingTimeInterval(DispatchTracker.pendingExpiry + 1))

        #expect(ledger.scopes == [.session(id: "s1"), .session(id: "s1")])
    }

    /// The pane needs the briefs to put its activity lines under. It reads
    /// them from here rather than keeping a second copy that can drift.
    @Test("the open dispatches for a session can be read, oldest first")
    func pendingIsReadable() {
        let tracker = DispatchTracker()
        tracker.record(sessionID: "s1", brief: "first", token: "T1", transcriptOffset: 0)
        tracker.record(sessionID: "s1", brief: "second", token: "T2", transcriptOffset: 0)

        #expect(tracker.pending(for: "s1").map(\.brief) == ["first", "second"])
        #expect(tracker.pending(for: "unknown").isEmpty)
    }
}
