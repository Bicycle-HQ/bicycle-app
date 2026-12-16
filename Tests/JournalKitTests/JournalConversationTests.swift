import Foundation
import Testing
import Base
@testable import JournalKit

// Turns in, turns out, and a summary that is always about raw turns.

@Suite("Journal as ConversationLedger")
struct JournalConversationTests {
    private let board = UUID()
    private var scope: ConversationScope { .board(id: board, sessionID: "s") }

    @Test("turns round-trip as messages, oldest first, with canvas mapped to assistant")
    func turnsRoundTrip() throws {
        let j = try Journal.inMemory()
        try j.recordTurn(scope, speaker: .user, text: "hello")
        try j.recordTurn(scope, speaker: .canvas, text: "hi there")
        let msgs = try j.allTurns(scope)
        #expect(msgs == [ConversationMessage(role: .user, text: "hello"),
                         ConversationMessage(role: .assistant, text: "hi there")])
    }

    @Test("recentTurns returns the newest N, still oldest-first")
    func recentIsNewestN() throws {
        let j = try Journal.inMemory()
        for i in 1...30 { try j.recordTurn(scope, speaker: .user, text: "\(i)") }
        let recent = try j.recentTurns(scope, count: 20)
        #expect(recent.count == 20)
        #expect(recent.first?.text == "11" && recent.last?.text == "30")
    }

    @Test("a board scope spans sessions; a session scope does not see the board's other session")
    func scopes() throws {
        let j = try Journal.inMemory()
        try j.recordTurn(.board(id: board, sessionID: "s1"), speaker: .user, text: "on s1")
        try j.recordTurn(.board(id: board, sessionID: "s2"), speaker: .user, text: "on s2")
        try j.recordTurn(.session(id: "s1"), speaker: .user, text: "no board")
        #expect(try j.allTurns(.board(id: board, sessionID: "s1")).map(\.text) == ["on s1", "on s2"])
        #expect(try j.allTurns(.session(id: "s1")).map(\.text) == ["on s1", "no board"])
    }

    @Test("latestSummary is the newest one, and nil before any exists")
    func latestSummary() throws {
        let j = try Journal.inMemory()
        #expect(try j.latestSummary(scope) == nil)
        try j.recordSummary(scope, summary: ConversationSummary(text: "old", coversThroughEventID: 1))
        try j.recordSummary(scope, summary: ConversationSummary(text: "new", coversThroughEventID: 2))
        #expect(try j.latestSummary(scope)?.text == "new")
    }

    @Test("newestTurnID is what a summary should claim to cover")
    func newestTurnID() throws {
        let j = try Journal.inMemory()
        #expect(try j.newestTurnID(scope) == nil)
        try j.recordTurn(scope, speaker: .user, text: "a")
        let e = try j.append(JournalEvent(sessionID: "s", boardID: board, kind: .turn(speaker: .user, text: "b")))
        try j.recordSummary(scope, summary: ConversationSummary(text: "x", coversThroughEventID: 0))  // not a turn
        #expect(try j.newestTurnID(scope) == e.id)
    }

    @Test("the summary event survives a round trip")
    func summaryRoundTrip() throws {
        let j = try Journal.inMemory()
        let s = ConversationSummary(text: "we agreed on X", coversThroughEventID: 42, generatedAt: Date(timeIntervalSince1970: 5))
        try j.recordSummary(scope, summary: s)
        #expect(try j.latestSummary(scope) == s)
    }
}
