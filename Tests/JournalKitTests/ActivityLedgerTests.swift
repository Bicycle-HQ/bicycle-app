import Foundation
import Testing
import Base
import Compose
import Stage
import Work
import GRDB
@testable import JournalKit

// A board's activity survives quit and relaunch. Every test opens an in-memory database.

private let board = UUID()
private let otherBoard = UUID()
private let session = "sess-1"

private func append(_ fact: ActivityFact, run: UUID, board: UUID = board,
                    island: String = "working-1", at: Double) -> ActivityAppend {
    ActivityAppend(boardID: board, sessionID: session, runID: run, islandID: island,
                   at: Date(timeIntervalSince1970: at), fact: fact)
}

private func call(_ n: Int, at: Double) -> [ActivityAppend] {
    let run = fixedRun
    return [
        append(.toolUse(id: "t\(n)", title: "Read file \(n)", tool: "Read",
                        preview: "Read src/\(n).swift", path: "src/\(n).swift"), run: run, at: at),
        append(.toolResult(toolUseID: "t\(n)", summary: "\(n) lines", isError: false), run: run, at: at + 0.1)
    ]
}

private let fixedRun = UUID()

@Suite("ActivityLedger")
struct ActivityLedgerTests {

    // MARK: - Round trip

    @Test("every fact survives a round trip, in the order it was written")
    func roundTrip() throws {
        let j = try Journal.inMemory()
        let run = UUID()
        let facts: [ActivityFact] = [
            .runStarted(brief: "why does IslandPlacer fall back?", verb: "claude", cwd: "/repo",
                        parentIslandID: "answer-1", parentRule: "click"),
            .assistantText("It falls back when the layout engine has no free column."),
            .toolUse(id: "t1", title: "Read IslandPlacer.swift", tool: "Read",
                     preview: "Read Sources/CanvasCore/Canvas/IslandPlacer.swift",
                     path: "Sources/CanvasCore/Canvas/IslandPlacer.swift"),
            .toolResult(toolUseID: "t1", summary: "212 lines", isError: false),
            .waiting(toolUseID: "t1", tool: "Read", seconds: 60),
            .permission(tool: "Bash"),
            .runEnded(rule: "answered", text: "It falls back to the first free column.")
        ]
        try j.record(facts.enumerated().map { append($1, run: run, at: 1_800_000_000 + Double($0)) })

        let read = try j.events(runID: run)
        #expect(read.map(\.fact) == facts)
        #expect(read.map(\.islandID) == Array(repeating: "working-1", count: facts.count))
        #expect(read.first?.at == Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test("a run's facts are its own — another run on the same board does not leak in")
    func scopedToRun() throws {
        let j = try Journal.inMemory()
        let mine = UUID(), theirs = UUID()
        try j.record([
            append(.assistantText("mine"), run: mine, at: 1),
            append(.assistantText("theirs"), run: theirs, at: 2)
        ])
        #expect(try j.events(runID: mine).map(\.fact) == [.assistantText("mine")])
        #expect(try j.events(runID: theirs).map(\.fact) == [.assistantText("theirs")])
    }

    // MARK: - The cap

    @Test("the cap keeps the NEWEST maxSteps calls, and drops what was said about the dropped ones")
    func capKeepsNewest() throws {
        let j = try Journal.inMemory()
        let over = WorkingDocumentBuilder.maxSteps + 5
        // One batch per call, so the trim runs once per flush as in production.
        for n in 0..<over { try j.record(call(n, at: Double(n))) }

        let read = try j.events(runID: fixedRun)
        let calls = read.compactMap { record -> String? in
            if case let .toolUse(id, _, _, _, _) = record.fact { return id } else { return nil }
        }
        #expect(calls.count == WorkingDocumentBuilder.maxSteps)
        #expect(calls.first == "t5", "the five oldest calls scrolled out of the cap")
        #expect(calls.last == "t\(over - 1)", "the newest call is kept")
        // A result whose call was dropped replays as an orphaned error row.
        let results = read.compactMap { record -> String? in
            if case let .toolResult(id, _, _) = record.fact { return id } else { return nil }
        }
        #expect(!results.contains("t0"))
        #expect(results.count == WorkingDocumentBuilder.maxSteps)
    }

    @Test("the run's start survives the cap — a run with no brief is a run with no name")
    func capKeepsTheStart() throws {
        let j = try Journal.inMemory()
        try j.record([append(.runStarted(brief: "the question", verb: "claude", cwd: "/repo",
                                         parentIslandID: nil, parentRule: "none"),
                             run: fixedRun, at: -1)])
        for n in 0..<(WorkingDocumentBuilder.maxSteps + 5) { try j.record(call(n, at: Double(n))) }
        #expect(try j.runs(boardID: board).map(\.brief) == ["the question"])
    }

    // MARK: - Runs

    @Test("runs fold to their brief, their verb and how they ended")
    func runsFold() throws {
        let j = try Journal.inMemory()
        let answered = UUID(), quit = UUID()
        try j.record([
            append(.runStarted(brief: "first", verb: "claude", cwd: "/repo",
                               parentIslandID: nil, parentRule: "none"),
                   run: answered, island: "working-a", at: 10),
            append(.toolUse(id: "t1", title: "Read x", tool: "Read", preview: "Read x", path: "x"),
                   run: answered, island: "working-a", at: 11),
            append(.runEnded(rule: "answered", text: "the answer"),
                   run: answered, island: "working-a", at: 12),
            append(.runStarted(brief: "second", verb: "codex", cwd: "/other",
                               parentIslandID: "working-a", parentRule: "model"),
                   run: quit, island: "working-b", at: 20),
            append(.assistantText("halfway through"), run: quit, island: "working-b", at: 21)
        ])

        let runs = try j.runs(boardID: board)
        #expect(runs.map(\.brief) == ["first", "second"], "oldest first")
        guard runs.count == 2 else { return }
        #expect(runs[0].isTerminal)
        #expect(runs[0].rule == "answered")
        #expect(runs[0].outcome == "the answer")
        #expect(runs[0].verb == .claude)
        #expect(runs[0].islandID == "working-a")
        #expect(runs[0].lastAt == Date(timeIntervalSince1970: 12))
        #expect(!runs[1].isTerminal, "Canvas quit before this one ended")
        #expect(runs[1].rule == nil)
        #expect(runs[1].verb == .codex)
        #expect(runs[1].cwd == "/other")
        #expect(runs[1].lastAt == Date(timeIntervalSince1970: 21))
    }

    @Test("a run whose start was never written is skipped, not invented")
    func runWithNoStart() throws {
        let j = try Journal.inMemory()
        try j.record([append(.assistantText("orphan"), run: UUID(), at: 1)])
        #expect(try j.runs(boardID: board).isEmpty)
    }

    // MARK: - Purge

    @Test("purge forgets one board and leaves every other board alone")
    func purgeIsBoardScoped() throws {
        let j = try Journal.inMemory()
        let mine = UUID(), theirs = UUID()
        try j.record([
            append(.runStarted(brief: "mine", verb: "claude", cwd: "/a", parentIslandID: nil, parentRule: "none"),
                   run: mine, at: 1),
            append(.runStarted(brief: "theirs", verb: "claude", cwd: "/b", parentIslandID: nil, parentRule: "none"),
                   run: theirs, board: otherBoard, at: 2)
        ])

        try j.purge(boardID: board)

        #expect(try j.runs(boardID: board).isEmpty)
        #expect(try j.events(runID: mine).isEmpty)
        #expect(try j.runs(boardID: otherBoard).map(\.brief) == ["theirs"])
    }

    @Test("purge leaves the canvas event log untouched — a board still replays")
    func purgeDoesNotTouchEvents() throws {
        let j = try Journal.inMemory()
        try j.append(JournalEvent(sessionID: session, boardID: board, kind: .turn(speaker: .user, text: "hi")))
        try j.record([append(.assistantText("x"), run: UUID(), at: 1)])

        try j.purge(boardID: board)

        #expect(try j.events(boardID: board).count == 1, "the turn is still there")
    }

    // MARK: - Size

    /// On-disk size of a worst-case run of rendered facts: about 227 bytes a fact, 22 KB for 100 facts.
    @Test("a 100-fact run costs about 22 KB of payload — worst case, every paragraph at the cap")
    func measuredSize() throws {
        let j = try Journal.inMemory()
        let run = UUID()
        var facts: [ActivityFact] = [
            .runStarted(brief: String(repeating: "why does the lookup lane fork? ", count: 4),
                        verb: "claude", cwd: "/Users/someone/canvas-mac",
                        parentIslandID: "working-\(UUID().uuidString.lowercased())", parentRule: "focused")
        ]
        for n in 0..<33 {
            facts.append(.toolUse(id: "toolu_01ABCDEFGHIJKLMNOPQR\(n)",
                                  title: "Read the coordinator that owns the run",
                                  tool: "Read",
                                  preview: "Read Sources/CanvasCore/Lookup/LookupCoordinator.swift",
                                  path: "Sources/CanvasCore/Lookup/LookupCoordinator.swift"))
            facts.append(.toolResult(toolUseID: "toolu_01ABCDEFGHIJKLMNOPQR\(n)",
                                     summary: "547 lines of Swift, 3 matches", isError: false))
            if n < 32 {
                // 300 = `WorkingDocumentBuilder.maxFoundSoFarLength`, internal to CanvasCore.
                facts.append(.assistantText(String(repeating: "a", count: 300)))
            }
        }
        facts.append(.runEnded(rule: "answered", text: "It forks when the parent transcript is small."))
        #expect(facts.count == 100)

        try j.record(facts.enumerated().map { append($1, run: run, at: Double($0)) })

        let (rows, bytes): (Int, Int) = try j.queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM activity WHERE runID = ?",
                              arguments: [run.uuidString]) ?? 0,
             try Int.fetchOne(db, sql: "SELECT SUM(LENGTH(payload)) FROM activity WHERE runID = ?",
                              arguments: [run.uuidString]) ?? 0)
        }
        #expect(rows == 100, "the cap is 40 CALLS, and this run has 33")
        #expect(bytes < 25_000, "measured \(bytes) bytes for \(rows) rows")
    }
}
