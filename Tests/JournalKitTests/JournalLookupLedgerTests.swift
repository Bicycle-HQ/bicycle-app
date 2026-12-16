import Foundation
import Testing
import Base
import Work
@testable import JournalKit

// A lookup is journaled before its process spawns, and open lookups are folded back at launch.

@Suite("Journal as LookupLedger")
struct JournalLookupLedgerTests {
    private let board = UUID()
    private var scope: ConversationScope { .board(id: board, sessionID: "main") }

    @Test("a started lookup is open until answered, failed or cancelled")
    func foldsOpenLookups() throws {
        let j = try Journal.inMemory()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        try j.recordStarted(scope, runID: a, brief: "callers of X", cwd: "/r", parentSessionID: "main", verb: .claude)
        try j.recordStarted(scope, runID: b, brief: "what does Y do", cwd: "/r", parentSessionID: "main", verb: .claude)
        try j.recordStarted(scope, runID: c, brief: "cancel me", cwd: "/r", parentSessionID: nil, verb: .claude)
        try j.recordStarted(scope, runID: d, brief: "fail me", cwd: "/r", parentSessionID: "main", verb: .claude)
        try j.recordAnswered(scope, runID: a, answer: LookupAnswer(spoken: "four", detail: "four callers"))
        try j.recordCancelled(scope, runID: c)
        try j.recordFailed(scope, runID: d, reason: "it timed out")

        let open = try j.openLookups()
        #expect(open.map(\.runID) == [b])
        #expect(open.first?.brief == "what does Y do")
        #expect(open.first?.sessionID == "main")
        #expect(open.first?.boardID == board)
        #expect(open.first?.parentSessionID == "main")
        #expect(open.first?.verb == .claude)
    }

    @Test("an open lookup survives relaunch — over a real file")
    func survivesRelaunch() throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ll-\(UUID()).sqlite").path
        let run = UUID()
        do {
            let j = try Journal(path: path)
            try j.recordStarted(scope, runID: run, brief: "b", cwd: "/r", parentSessionID: "main", verb: .claude)
        }   // ← Canvas quits here, mid-lookup
        let open = try Journal(path: path).openLookups()
        #expect(open.map(\.runID) == [run])
    }

    @Test("the answer is kept in full, and the events read back by session")
    func answerIsKept() throws {
        let j = try Journal.inMemory()
        let run = UUID()
        try j.recordStarted(scope, runID: run, brief: "b", cwd: "/r", parentSessionID: "main", verb: .claude)
        try j.recordAnswered(scope, runID: run, answer: LookupAnswer(spoken: "s", detail: "d", costUSD: 0.5))
        let kinds = try j.events(sessionID: "main").map(\.kind)
        guard case .lookupAnswered(let id, let spoken, let detail, let cost, _, _, _) = kinds.last else {
            Issue.record("expected lookupAnswered last, got \(String(describing: kinds.last))"); return
        }
        #expect(id == run && spoken == "s" && detail == "d" && cost == 0.5)
    }

    /// Rows and vocabulary are stored with the answer, because the island is authored from the journal.
    @Test("facts and terms are kept with the answer")
    func factsAndTermsAreKept() throws {
        let j = try Journal.inMemory()
        let run = UUID()
        try j.recordAnswered(scope, runID: run, answer: LookupAnswer(
            spoken: "s", detail: "d",
            facts: #"[{"id":"VOI-80","state":"Todo"}]"#,
            terms: [LookupTerm(term: "fork", explanation: "A copy of the parent session's history.")]
        ))
        guard case .lookupAnswered(_, _, _, _, let facts, let terms, _) = try j.events(sessionID: "main").map(\.kind).last else {
            Issue.record("expected lookupAnswered last"); return
        }
        #expect(facts == #"[{"id":"VOI-80","state":"Todo"}]"#)
        #expect(terms == [LookupTerm(term: "fork", explanation: "A copy of the parent session's history.")])
    }

    /// Rows without `facts` or `terms` keys must still decode.
    @Test("a lookupAnswered row written before facts existed still decodes")
    func preFactsRowStillDecodes() throws {
        let legacy = #"{"lookupAnswered":{"runID":"6B1B4A2E-2E77-4E6E-9C0E-1E1A5F0C7A11","spoken":"s","detail":"d"}}"#
        let kind = try JSONDecoder().decode(JournalEvent.Kind.self, from: Data(legacy.utf8))
        guard case .lookupAnswered(_, let spoken, let detail, let cost, let facts, let terms, _) = kind else {
            Issue.record("expected lookupAnswered, got \(kind)"); return
        }
        #expect(spoken == "s" && detail == "d" && cost == nil)
        #expect(facts == nil && terms == nil)
    }
}
