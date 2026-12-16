import Foundation
import GRDB
import Testing
import Base
import KnowledgeBase
@testable import JournalKit

// The comprehension-signal writer and queries: `signals(...)` folds over `Journal.events(boardID:)`, newest first, by anchor and/or case name.

@Suite("SignalLedger over a real Journal")
struct JournalSignalQueryTests {

    private func ledger() throws -> (SignalLedger, Journal) {
        let journal = try Journal.inMemory()
        return (SignalLedger(store: journal), journal)
    }

    // MARK: - Round trip, per anchor kind

    @Test("a signal recorded against a session anchor is read back")
    func roundTripSession() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "block-3"), anchor: .session("s-1"), boardID: board)

        let signals = try ledger.signals(anchor: .session("s-1"), boardID: board)
        #expect(signals.count == 1)
        #expect(signals.first?.outcome == .known(.askedAbout(location: "block-3")))
        #expect(signals.first?.anchor == .session("s-1"))
        #expect(signals.first?.boardID == board)
    }

    @Test("a signal recorded against a ticket anchor is read back")
    func roundTripTicket() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.chose(option: "B", because: "cheaper"), anchor: .ticket("VOI-51"), boardID: board)

        let signals = try ledger.signals(anchor: .ticket("VOI-51"), boardID: board)
        #expect(signals.map(\.outcome) == [.known(.chose(option: "B", because: "cheaper"))])
    }

    @Test("a signal recorded against a pull-request anchor is read back")
    func roundTripPullRequest() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.answered(correctly: true), anchor: .pullRequest("https://x/pr/1"), boardID: board)

        let signals = try ledger.signals(anchor: .pullRequest("https://x/pr/1"), boardID: board)
        #expect(signals.map(\.outcome) == [.known(.answered(correctly: true))])
    }

    @Test("a signal recorded against a topic anchor is read back")
    func roundTripTopic() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.corrected(what: "the diagram's arrow"), anchor: .topic("CRDTs"), boardID: board)

        let signals = try ledger.signals(anchor: .topic("CRDTs"), boardID: board)
        #expect(signals.map(\.outcome) == [.known(.corrected(what: "the diagram's arrow"))])
    }

    // MARK: - Anchor + case filter

    @Test("signals(anchor:case:) returns only that anchor's rows of that case")
    func anchorAndCaseFilter() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "a"), anchor: .session("s-1"), boardID: board)
        try ledger.record(.chose(option: "X", because: nil), anchor: .session("s-1"), boardID: board)
        try ledger.record(.askedAbout(location: "b"), anchor: .session("s-2"), boardID: board)

        let asked = try ledger.signals(anchor: .session("s-1"), case: .askedAbout, boardID: board)
        #expect(asked.map(\.outcome) == [.known(.askedAbout(location: "a"))])
    }

    @Test("signals(case:) returns every anchor's rows of that case")
    func caseOnlyFilter() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "a"), anchor: .session("s-1"), boardID: board)
        try ledger.record(.askedAbout(location: "b"), anchor: .ticket("VOI-1"), boardID: board)
        try ledger.record(.chose(option: "X", because: nil), anchor: .session("s-1"), boardID: board)

        let asked = try ledger.signals(case: .askedAbout, boardID: board)
        #expect(asked.count == 2)
        #expect(asked.allSatisfy { if case .known(.askedAbout) = $0.outcome { true } else { false } })
    }

    // MARK: - Newest first

    @Test("signals(anchor:) comes back newest first")
    func newestFirstOrdering() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "first"), anchor: .session("s-1"), boardID: board)
        try ledger.record(.askedAbout(location: "second"), anchor: .session("s-1"), boardID: board)
        try ledger.record(.askedAbout(location: "third"), anchor: .session("s-1"), boardID: board)

        let locations = try ledger.signals(anchor: .session("s-1"), boardID: board).compactMap {
            if case let .known(.askedAbout(location)) = $0.outcome { location } else { nil }
        }
        #expect(locations == ["third", "second", "first"])
    }

    @Test("signals(case:) also comes back newest first")
    func newestFirstAcrossAnchors() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.chose(option: "1", because: nil), anchor: .session("s-1"), boardID: board)
        try ledger.record(.chose(option: "2", because: nil), anchor: .ticket("t"), boardID: board)

        let options = try ledger.signals(case: .chose, boardID: board).compactMap {
            if case let .known(.chose(option, _)) = $0.outcome { option } else { nil }
        }
        #expect(options == ["2", "1"])
    }

    // MARK: - Unrecognized case, surfaced not dropped

    @Test("a signalCase this build has never heard of is surfaced as .unrecognized, not dropped")
    func unrecognizedCaseIsSurfaced() throws {
        let (ledger, journal) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "known"), anchor: .session("s-1"), boardID: board)
        // Written directly, bypassing `record`, as a newer producer would.
        try journal.append(JournalEvent(
            sessionID: board.uuidString, boardID: board,
            kind: .comprehensionSignal(anchorKind: "session", anchorID: "s-1",
                                       signalCase: "reconsidered", detail: "flip-flopped")))

        let signals = try ledger.signals(anchor: .session("s-1"), boardID: board)
        #expect(signals.count == 2)
        #expect(signals.first?.outcome == .unrecognized(raw: "reconsidered", detail: "flip-flopped"))
        // The known row is still there, untouched by the unknown one beside it.
        #expect(signals.last?.outcome == .known(.askedAbout(location: "known")))
    }

    @Test("an unrecognized row never matches a case-name filter")
    func unrecognizedNeverMatchesACaseFilter() throws {
        let (_, journal) = try ledger()
        let ledger = SignalLedger(store: journal)
        let board = UUID()
        try journal.append(JournalEvent(
            sessionID: board.uuidString, boardID: board,
            kind: .comprehensionSignal(anchorKind: "session", anchorID: "s-1",
                                       signalCase: "reconsidered", detail: nil)))

        #expect(try ledger.signals(case: .askedAbout, boardID: board).isEmpty)
        #expect(try ledger.signals(anchor: .session("s-1"), case: .askedAbout, boardID: board).isEmpty)
        // But the unfiltered anchor query still surfaces it.
        #expect(try ledger.signals(anchor: .session("s-1"), boardID: board).count == 1)
    }

    // MARK: - Cross-board isolation

    @Test("two boards never leak into each other's signals — same anchor, same case, different board")
    func crossBoardIsolation() throws {
        let (ledger, _) = try ledger()
        let boardA = UUID()
        let boardB = UUID()
        try ledger.record(.askedAbout(location: "on A"), anchor: .session("shared-id"), boardID: boardA)
        try ledger.record(.askedAbout(location: "on B"), anchor: .session("shared-id"), boardID: boardB)

        let onA = try ledger.signals(anchor: .session("shared-id"), boardID: boardA)
        let onB = try ledger.signals(anchor: .session("shared-id"), boardID: boardB)
        #expect(onA.map(\.outcome) == [.known(.askedAbout(location: "on A"))])
        #expect(onB.map(\.outcome) == [.known(.askedAbout(location: "on B"))])

        // Same isolation holds for the case-only query.
        #expect(try ledger.signals(case: .askedAbout, boardID: boardA).count == 1)
        #expect(try ledger.signals(case: .askedAbout, boardID: boardB).count == 1)
    }

    @Test("a board with no signals reads back empty, not the other board's rows")
    func emptyBoardStaysEmpty() throws {
        let (ledger, _) = try ledger()
        let recorded = UUID()
        let untouched = UUID()
        try ledger.record(.corrected(what: "x"), anchor: .topic("t"), boardID: recorded)

        #expect(try ledger.signals(anchor: .topic("t"), boardID: untouched).isEmpty)
        #expect(try ledger.signals(case: .corrected, boardID: untouched).isEmpty)
    }

    // MARK: - One repository, every board

    private static let repo = "/Users/x/canvas-mac"
    private static let otherRepo = "/Users/x/something-else"

    /// The one query that is not board-scoped: boards of the same checkout share a repository.
    @Test("a repository's block signals come back from every board of it, newest first, and no other's")
    func signalsAcrossBoardsOfOneRepository() throws {
        let (ledger, journal) = try ledger()
        let first = UUID(), second = UUID(), elsewhere = UUID()
        try ledger.record(.askedAbout(location: "Why does #22 start cold?"),
                          anchor: .block(islandID: "island-1", blockID: "s2"),
                          boardID: first, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "What breaks without #22?"),
                          anchor: .block(islandID: "island-9", blockID: "s5"),
                          boardID: second, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "Why is #22 shaped this way?"),
                          anchor: .block(islandID: "island-3", blockID: "s1"),
                          boardID: elsewhere, repoPath: Self.otherRepo)

        let stored = SignalLedger.canonicalRepoPath(Self.repo)
        let rows = try journal.signals(anchorKind: "block", repoPath: stored, limit: 10)
        #expect(rows.map(\.boardID) == [second, first], "newest first, and both boards")
        #expect(try journal.signals(anchorKind: "block",
                                    repoPath: SignalLedger.canonicalRepoPath(Self.otherRepo), limit: 10)
            .map(\.boardID) == [elsewhere])
        #expect(try journal.signals(anchorKind: "block", repoPath: "/nowhere", limit: 10).isEmpty)
        // The anchor kind narrows too: these three are all block anchors.
        #expect(try journal.signals(anchorKind: "document", repoPath: stored, limit: 10).isEmpty)
        #expect(try journal.signals(anchorKind: "block", repoPath: stored, limit: 1).count == 1)
    }

    /// Trailing slashes and the `/tmp` symlink must not split one checkout into two repositories.
    @Test("a trailing slash and a symlinked path are the same repository")
    func repositoryPathsAreCanonicalised() throws {
        // A real directory and symlink; resolution needs the path to exist.
        let files = FileManager.default
        let name = "canvas-mac-voi54-\(UUID().uuidString)"
        let real = "/tmp/\(name)"
        let link = "/tmp/\(name)-link"
        try files.createDirectory(atPath: real, withIntermediateDirectories: true)
        try files.createSymbolicLink(atPath: link, withDestinationPath: real)
        defer {
            try? files.removeItem(atPath: link)
            try? files.removeItem(atPath: real)
        }

        let (ledger, journal) = try ledger()
        try ledger.record(.askedAbout(location: "Why does #22 open the file twice?"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: UUID(), repoPath: link + "/")

        // Stored in one standardised form; every spelling below lands on it.
        let stored = SignalLedger.canonicalRepoPath(link)
        #expect(stored == real)
        #expect(try journal.signals(anchorKind: "block", repoPath: stored, limit: 10).count == 1)

        // And found again under every spelling of the same checkout.
        for spelling in [link, link + "/", real, real + "/",
                         "/private/tmp/\(name)", "/private/tmp/\(name)/"] {
            #expect(try ledger.priorQuestions(repoPath: spelling, subject: "#22").count == 1,
                    "not found under \(spelling)")
        }
        #expect(try ledger.priorQuestions(repoPath: "/private/tmp/\(name)-other",
                                          subject: "#22").isEmpty)
    }

    /// The index is partial, so appends with a NULL `repoPath` pay no b-tree insert.
    @Test("the repository index covers only the rows that have one")
    func repositoryIndexIsPartial() throws {
        let journal = try Journal.inMemory()
        let indexes: [String: String?] = try journal.queue.read { db in
            var found: [String: String?] = [:]
            for row in try Row.fetchAll(db, sql: """
            SELECT name, sql FROM sqlite_master WHERE type = 'index' AND tbl_name = 'events'
            """) {
                found[row["name"] as String] = row["sql"] as String?
            }
            return found
        }
        #expect(indexes["events_on_repoPath"] == nil, "the unconditional index is gone")
        guard let partial = indexes["events_on_repoPath_present"] ?? nil else {
            Issue.record("no partial index on repoPath; have \(indexes.keys.sorted())"); return
        }
        #expect(partial.contains("WHERE repoPath IS NOT NULL"))
    }

    /// A question asked on one board reaches the reader of the same change on another.
    @Test("priorQuestions returns the subject's block questions, newest first, at most three")
    func priorQuestionsForASubject() throws {
        let (ledger, _) = try ledger()
        let first = UUID(), second = UUID()
        try ledger.record(.askedAbout(location: "Why does #22 open the file twice?"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: first, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "What was there before #22?"),
                          anchor: .block(islandID: "i1", blockID: "s2"),
                          boardID: first, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "Does #22 change the ordering?"),
                          anchor: .block(islandID: "i9", blockID: "s3"),
                          boardID: second, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "Is #22 worth the extra hop?"),
                          anchor: .block(islandID: "i9", blockID: "s4"),
                          boardID: second, repoPath: Self.repo)

        let questions = try ledger.priorQuestions(repoPath: Self.repo, subject: "#22")
        #expect(questions.map(\.blockID) == ["s4", "s3", "s2"], "newest first, capped at three")
        #expect(questions.first?.question == "Is #22 worth the extra hop?")
    }

    @Test("a question about another subject, on another anchor, or of another case is not a prior question")
    func priorQuestionsNarrowToTheSubject() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "Why does #22 open the file twice?"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: board, repoPath: Self.repo)
        // Another subject entirely.
        try ledger.record(.askedAbout(location: "What does VOI-40 stub out?"),
                          anchor: .block(islandID: "i1", blockID: "s2"),
                          boardID: board, repoPath: Self.repo)
        // The right subject, anchored on the document: no block to answer after.
        try ledger.record(.askedAbout(location: "Is #22 merged?"),
                          anchor: .document(islandID: "i1"),
                          boardID: board, repoPath: Self.repo)
        // The right subject on a block, but a reaction rather than a question.
        try ledger.record(.corrected(what: "#22 landed on Tuesday, not Monday"),
                          anchor: .block(islandID: "i1", blockID: "s3"),
                          boardID: board, repoPath: Self.repo)

        #expect(try ledger.priorQuestions(repoPath: Self.repo, subject: "#22")
            .map(\.blockID) == ["s1"])
        #expect(try ledger.priorQuestions(repoPath: Self.repo, subject: "VOI-40")
            .map(\.blockID) == ["s2"])
    }

    /// Two questions at one block would collide as `<blockID>Asked`.
    @Test("only the newest question at a block is a prior question")
    func priorQuestionsKeepOnePerBlock() throws {
        let (ledger, _) = try ledger()
        let board = UUID()
        try ledger.record(.askedAbout(location: "Why does #22 do that? — first ask"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: board, repoPath: Self.repo)
        try ledger.record(.askedAbout(location: "Why does #22 do that? — asked again"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: board, repoPath: Self.repo)

        let questions = try ledger.priorQuestions(repoPath: Self.repo, subject: "#22")
        #expect(questions.count == 1)
        #expect(questions.first?.question == "Why does #22 do that? — asked again")
    }

    /// A question with no named change has no subject.
    @Test("no subject fetches nothing")
    func priorQuestionsWithoutASubject() throws {
        let (ledger, _) = try ledger()
        try ledger.record(.askedAbout(location: "Why does #22 open the file twice?"),
                          anchor: .block(islandID: "i1", blockID: "s1"),
                          boardID: UUID(), repoPath: Self.repo)
        #expect(try ledger.priorQuestions(repoPath: Self.repo, subject: nil).isEmpty)
        #expect(try ledger.priorQuestions(repoPath: Self.repo, subject: "").isEmpty)
    }

    /// A row with no `repoPath` reads back as a signal with no repository.
    @Test("a signal row written before VOI-54 still decodes, with no repository")
    func preMigrationRowDecodesWithNoRepoPath() throws {
        let legacy = #"""
        {"comprehensionSignal":{"anchorKind":"block","anchorID":"i1#s1","signalCase":"askedAbout",\#
        "detail":"{\"location\":\"Why does #22 open the file twice?\"}"}}
        """#
        let kind = try JSONDecoder().decode(JournalEvent.Kind.self, from: Data(legacy.utf8))
        guard case let .comprehensionSignal(anchorKind, anchorID, signalCase, detail, repoPath) = kind else {
            Issue.record("expected comprehensionSignal, got \(kind)"); return
        }
        #expect(anchorKind == "block" && anchorID == "i1#s1" && signalCase == "askedAbout")
        #expect(detail?.contains("Why does #22 open the file twice?") == true)
        #expect(repoPath == nil, "an older build recorded no repository, and nothing invents one for it")

        // It reads back in board-scoped queries and in no repository query.
        let (ledger, journal) = try ledger()
        let board = UUID()
        try journal.append(JournalEvent(sessionID: board.uuidString, boardID: board, kind: kind))
        #expect(try ledger.signals(case: .askedAbout, boardID: board).count == 1)
        #expect(try journal.signals(anchorKind: "block", repoPath: Self.repo, limit: 10).isEmpty)
        #expect(try ledger.priorQuestions(repoPath: Self.repo, subject: "#22").isEmpty)
    }
}
