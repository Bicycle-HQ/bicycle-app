import Foundation
import Testing
@testable import Base
@testable import Compose
import CanvasAssembly

// VOI-69: the summariser reads ALL turns, never a previous summary, and
// runs off the path. Driven with a fake ledger and a fake `claude`.

private final class FakeLedger: ConversationLedger, TurnIDReading, @unchecked Sendable {
    var turns: [ConversationMessage] = []
    var summaries: [ConversationSummary] = []
    var newest: Int64? = nil
    var allTurnsCalls = 0
    var latestSummaryCalls = 0

    func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {}
    func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
    func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] { Array(turns.suffix(count)) }
    func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { allTurnsCalls += 1; return turns }
    func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { latestSummaryCalls += 1; return summaries.last }
    func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws { summaries.append(summary) }
    func newestTurnID(_ scope: ConversationScope) throws -> Int64? { newest }
    func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { turns.reduce(0) { $0 + $1.estimatedTokens } }
}

/// A `claude` stand-in: a shell script that emits a fixed envelope.
private func fakeClaude(emitting json: String) throws -> (binary: String, args: [String]) {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("fake-claude-\(UUID()).sh").path
    try "#!/bin/sh\ncat > /dev/null\nprintf '%s' '\(json)'\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return (path, [])
}

private func turns(_ n: Int) -> [ConversationMessage] {
    (1...n).map { ConversationMessage(role: $0 % 2 == 1 ? .user : .assistant, text: "turn \($0)") }
}

@Suite("ConversationSummarizer")
struct ConversationSummarizerTests {
    let scope = ConversationScope.session(id: "s")

    @Test("reads every turn and records a summary covering the newest one")
    func summarisesAllTurns() throws {
        let ledger = FakeLedger()
        ledger.turns = turns(10); ledger.newest = 99
        let opts = ConversationSummarizer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"summary":"we agreed on X"}}"#))
        let outcome = ConversationSummarizer.regenerate(scope, ledger: ledger, options: opts)
        guard case let .recorded(s) = outcome else { Issue.record("\(outcome)"); return }
        #expect(s.text == "we agreed on X")
        #expect(s.coversThroughEventID == 99)
        #expect(ledger.summaries.count == 1)
    }

    @Test("NEVER reads a previous summary — the invariant")
    func neverReadsPreviousSummary() throws {
        let ledger = FakeLedger()
        ledger.turns = turns(10); ledger.newest = 5
        ledger.summaries = [ConversationSummary(text: "stale", coversThroughEventID: 1)]
        let opts = ConversationSummarizer.Options(
            commandOverride: try fakeClaude(emitting: #"{"structured_output":{"summary":"fresh"}}"#))
        _ = ConversationSummarizer.regenerate(scope, ledger: ledger, options: opts)
        #expect(ledger.latestSummaryCalls == 0)
        #expect(ledger.allTurnsCalls == 1)
        #expect(ledger.summaries.last?.text == "fresh")
    }

    @Test("no turns: skipped, no model call, nothing recorded")
    func skipsEmptyConversation() throws {
        let ledger = FakeLedger()
        let opts = ConversationSummarizer.Options(commandOverride: ("/nonexistent/claude-must-not-run", []))
        #expect(ConversationSummarizer.regenerate(scope, ledger: ledger, options: opts) == .skipped(turnCount: 0))
        #expect(ledger.summaries.isEmpty)
    }

    @Test("a model that returns garbage is a stated failure, and nothing is recorded")
    func garbageIsFailure() throws {
        let ledger = FakeLedger()
        ledger.turns = turns(10); ledger.newest = 1
        let opts = ConversationSummarizer.Options(commandOverride: try fakeClaude(emitting: "not json"))
        guard case .failed = ConversationSummarizer.regenerate(scope, ledger: ledger, options: opts) else {
            Issue.record("expected failure"); return
        }
        #expect(ledger.summaries.isEmpty)
    }

    @Test("the prompt carries every turn, labelled by speaker")
    func promptShape() {
        let p = ConversationSummarizer.prompt(for: turns(4))
        #expect(p.contains("PERSON: turn 1") && p.contains("CANVAS: turn 2") && p.contains("PERSON: turn 3") && p.contains("CANVAS: turn 4"))
    }

    @Test("parse accepts both envelope shapes claude -p emits")
    func parseEnvelopes() {
        #expect(ConversationSummarizer.parse(Data(#"{"structured_output":{"summary":"a"}}"#.utf8)) == "a")
        #expect(ConversationSummarizer.parse(Data(#"{"result":"{\"summary\":\"b\"}"}"#.utf8)) == "b")
        #expect(ConversationSummarizer.parse(Data(#"{"result":""}"#.utf8)) == nil)
    }
}
