import Foundation
import Testing
@testable import Base
@testable import Compose
import CanvasAssembly

// VOI-69, the trigger: summarise when unsummarised turns reach a budget,
// over ALL turns, never a summary of a summary, one at a time.

/// A ledger that tracks what a summary would cover, so `unsummarisedTokens`
/// behaves like the real one: turns after the last summary count, the rest
/// do not. Each turn is worth exactly 1 token (4 chars) for arithmetic.
private final class BudgetLedger: ConversationLedger, TurnIDReading, @unchecked Sendable {
    private let lock = NSLock()
    private var turns: [(id: Int64, msg: ConversationMessage)] = []
    private(set) var summaries: [ConversationSummary] = []
    private(set) var allTurnsSeen: [Int] = []       // turn count at each regenerate

    func addTurn() {
        lock.lock(); defer { lock.unlock() }
        let id = Int64(turns.count + 1)
        turns.append((id, ConversationMessage(role: .user, text: "abcd")))   // 4 chars = 1 token
    }
    var turnCount: Int { lock.lock(); defer { lock.unlock() }; return turns.count }

    func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws { addTurn() }
    func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
    func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        lock.lock(); defer { lock.unlock() }; return turns.suffix(count).map(\.msg)
    }
    func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] {
        lock.lock(); defer { lock.unlock() }; allTurnsSeen.append(turns.count); return turns.map(\.msg)
    }
    func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? {
        lock.lock(); defer { lock.unlock() }; return summaries.last
    }
    func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {
        lock.lock(); defer { lock.unlock() }; summaries.append(summary)
    }
    func newestTurnID(_ scope: ConversationScope) throws -> Int64? {
        lock.lock(); defer { lock.unlock() }; return turns.last?.id
    }
    func unsummarisedTokens(_ scope: ConversationScope) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let since = summaries.last?.coversThroughEventID ?? 0
        return turns.filter { $0.id > since }.reduce(0) { $0 + $1.msg.estimatedTokens }
    }
}

/// A synchronous stand-in for the summariser: records a summary covering
/// the newest turn, immediately, so tests need no waiting.
private let instantSummarise: @Sendable (ConversationScope, any ConversationLedger & TurnIDReading) -> ConversationSummarizer.Outcome = { scope, ledger in
    let turns = (try? ledger.allTurns(scope)) ?? []
    guard let newest = try? ledger.newestTurnID(scope) else { return .skipped(turnCount: 0) }
    let s = ConversationSummary(text: "summary of \(turns.count)", coversThroughEventID: newest)
    try? ledger.recordSummary(scope, summary: s)
    return .recorded(s)
}

private func settle() async { try? await Task.sleep(for: .milliseconds(20)) }

/// Wait until the ledger holds `n` summaries, bounded. A fixed sleep was
/// load-sensitive: under a full suite the detached summariser had not
/// landed in 80 ms, the next `turnRecorded()` hit the single-flight guard,
/// and one summary covered everything. Polling states what the test
/// actually needs — the summary to have LANDED — rather than a guess at
/// how long that takes on a loaded machine.
private func waitForSummaries(_ n: Int, in ledger: BudgetLedger) async {
    for _ in 0..<200 where ledger.summaries.count < n { await settle() }
}

@Suite("ConversationSummaryScheduler")
struct ConversationSummarySchedulerTests {
    let scope = ConversationScope.session(id: "s")

    @Test("does not fire below the budget")
    func belowBudget() {
        let ledger = BudgetLedger()
        let sched = ConversationSummaryScheduler(scope: scope, ledger: ledger, budgetTokens: 10, run: instantSummarise)
        for _ in 1...9 { ledger.addTurn(); #expect(!sched.turnRecorded()) }
        #expect(ledger.summaries.isEmpty)
    }

    @Test("fires exactly when the budget is reached, and the summary covers the newest turn")
    func firesAtBudget() async {
        let ledger = BudgetLedger()
        let sched = ConversationSummaryScheduler(scope: scope, ledger: ledger, budgetTokens: 10, run: instantSummarise)
        for _ in 1...10 { ledger.addTurn() }
        #expect(sched.turnRecorded())
        await waitForSummaries(1, in: ledger)
        #expect(ledger.summaries.count == 1)
        #expect(ledger.summaries[0].coversThroughEventID == 10)
    }

    @Test("the SECOND summary is over ALL turns — 20, not 10 — never a summary of a summary")
    func secondSummaryIsOverEverything() async {
        // The case the design was stated in: budget 10, first summary at 10
        // turns, second at 20. The second must read all 20 raw turns.
        let ledger = BudgetLedger()
        let sched = ConversationSummaryScheduler(scope: scope, ledger: ledger, budgetTokens: 10, run: instantSummarise)
        for _ in 1...10 { ledger.addTurn() }
        _ = sched.turnRecorded(); await waitForSummaries(1, in: ledger)
        for _ in 11...20 { ledger.addTurn() }
        _ = sched.turnRecorded(); await waitForSummaries(2, in: ledger)
        #expect(ledger.allTurnsSeen == [10, 20])
        #expect(ledger.summaries.map(\.coversThroughEventID) == [10, 20])
    }

    @Test("after a summary lands, the budget counts from it — not from zero, not from the start")
    func budgetResetsToSummary() async {
        let ledger = BudgetLedger()
        let sched = ConversationSummaryScheduler(scope: scope, ledger: ledger, budgetTokens: 10, run: instantSummarise)
        for _ in 1...10 { ledger.addTurn() }
        _ = sched.turnRecorded(); await waitForSummaries(1, in: ledger)
        for _ in 11...19 { ledger.addTurn(); #expect(!sched.turnRecorded()) }   // 9 unsummarised: not yet
        ledger.addTurn()                                                        // 10th: now
        #expect(sched.turnRecorded())
    }

    @Test("never two in flight: a turn during generation does not start a second")
    func singleFlight() async {
        let ledger = BudgetLedger()
        let gate = DispatchSemaphore(value: 0)
        // Reads its turns BEFORE blocking, as the real summariser does —
        // it snapshots allTurns, then spends seconds in the model call.
        let slow: @Sendable (ConversationScope, any ConversationLedger & TurnIDReading) -> ConversationSummarizer.Outcome = { s, l in
            let turns = (try? l.allTurns(s)) ?? []
            let newest = (try? l.newestTurnID(s)) ?? 0
            gate.wait()                       // the "model call" — hold until released
            let summary = ConversationSummary(text: "summary of \(turns.count)", coversThroughEventID: newest)
            try? l.recordSummary(s, summary: summary)
            return .recorded(summary)
        }
        let sched = ConversationSummaryScheduler(scope: scope, ledger: ledger, budgetTokens: 10, run: slow)
        for _ in 1...10 { ledger.addTurn() }
        #expect(sched.turnRecorded())         // starts, and blocks on the gate
        // The detached task snapshots asynchronously; wait for it to have
        // read before adding the mid-flight turn, or the test races itself.
        for _ in 0..<50 where ledger.allTurnsSeen.isEmpty { await settle() }
        #expect(ledger.allTurnsSeen == [10])
        ledger.addTurn()
        #expect(!sched.turnRecorded())        // still in flight: refused
        gate.signal(); await waitForSummaries(1, in: ledger)
        #expect(ledger.summaries.count == 1)
        // The turn that arrived mid-flight is still unsummarised (11 > 10
        // covered). It is not lost — it is what the next trigger counts.
        #expect((try? ledger.unsummarisedTokens(scope)) == 1)
    }

    @Test("the default budget is 32,000 tokens")
    func defaultBudget() {
        #expect(ConversationSummaryScheduler.defaultBudgetTokens == 32_000)
        let ledger = BudgetLedger()
        #expect(ConversationSummaryScheduler(scope: scope, ledger: ledger).budgetTokens == 32_000)
    }
}
