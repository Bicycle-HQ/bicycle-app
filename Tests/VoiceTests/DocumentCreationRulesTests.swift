import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Compose

private let creationTurnID = UUID(uuidString: "13131313-0000-0000-0000-000000000000")!

private func plan(_ text: String, _ answers: JevAnswers?, board: Decide.BoardState = .empty,
                  t: Decide.Thresholds = .shipped) -> Decide.TurnPlan {
    let turn = Decide.Turn(id: creationTurnID, text: text, by: .localPerson, source: .speech, anchors: [],
                           at: Date(timeIntervalSince1970: 1))
    return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, t, channels: .shipped)
}

@Suite("Creating a document by voice")
struct DocumentCreationRulesTests {
    /// Words that ask for a new brief open the brief draft unsent, and Canvas asks what the agent should do.
    @Test("let's create a brief before sending an agent out opens a brief and asks for the job")
    func createBrief() {
        var a = JevAnswers(turnKind: .init(.document, confidence: 0.9))
        a.documentKind = .init("brief", confidence: 0.9)
        let made = plan("let's create a brief before sending an agent out", a, board: .empty)
        #expect(made.intent == .work(Decide.TaskRef(task: nil, action: .new, unclear: true)))
        #expect(made.pieces.map(\.content) == [.line(Decide.Line.askTask)])
        #expect(made.voiceBudget == .none)
    }

    @Test("an editable component with no kind named is a note")
    func defaultKind() {
        var a = JevAnswers(turnKind: .init(.document, confidence: 0.9))
        a.documentKind = .init("brief", confidence: 0.3)
        #expect(plan("I want an editable component with the plan", a, board: .empty).intent == .createDocument("note"))
    }

    @Test("let's work on this brief focuses the brief on screen instead of making another")
    func focusExisting() {
        var board = Decide.BoardState()
        board.editables = [.init(surface: "doc-1", kindID: "brief", title: "Offline sync", blocks: [], lastEdited: nil, sendable: true, sent: false)]
        var a = JevAnswers(turnKind: .init(.document, confidence: 0.9))
        a.documentKind = .init("brief", confidence: 0.9)
        let made = plan("let's work on this brief", a, board: board)
        #expect(made.intent == .focusDocument("doc-1"))
        #expect(made.pieces.map(\.content) == [.line("Okay, I'm on the Brief.")])
    }

    @Test("asking for a note while a brief is on screen makes a note")
    func otherKindCreates() {
        var board = Decide.BoardState()
        board.editables = [.init(surface: "doc-1", kindID: "brief", title: "Offline sync", blocks: [], lastEdited: nil, sendable: true, sent: false)]
        var a = JevAnswers(turnKind: .init(.document, confidence: 0.9))
        a.documentKind = .init("note", confidence: 0.9)
        #expect(plan("start a note", a, board: board).intent == .createDocument("note"))
    }

    @Test("the document criterion tells writing a brief first apart from sending an agent straight away")
    func contrastWithDoWork() {
        let questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: .empty, person: .localPerson))
        let criteria = (questions["turn_kind"] as? [String: Any])?["criteria"] as? [String: String]
        let document = criteria?["document"] ?? ""
        #expect(document.contains("Asking to write a brief, note, blog post or tweet is document"))
        #expect(document.contains("sending an agent straight away is do_work."))
    }

    @Test("a caret on an island that is not a document keeps the island path with one document on screen")
    func caretOnPlainIsland() {
        var board = Decide.BoardState(caret: Address(surface: "isl-1", part: "b1"))
        board.editables = [.init(surface: "doc-1", kindID: "brief", title: "Offline sync",
                                 blocks: [.init(key: "b-ctx", label: "Context: Boards save.")],
                                 lastEdited: nil, sendable: true, sent: false)]
        var a = JevAnswers(turnKind: .init(.edit, confidence: 0.9))
        a.editMode = .init(.dictate, confidence: 0.9)
        let made = plan("it has to work offline", a, board: board)
        #expect(made.intent == .edit(Address(surface: "isl-1", part: "b1"), .dictate))
        #expect(made.placement == .amend(Address(surface: "isl-1", part: "b1")))
    }

    @Test("the starting and on-the-document lines are Canvas's own fixed lines")
    func fixedLines() {
        #expect(CanvasLines.isFixedLine(Decide.Line.starting("brief")))
        #expect(CanvasLines.isFixedLine(Decide.Line.onDocument("Note")))
        #expect(!CanvasLines.isFixedLine("Starting a company takes years. Most fail."))
    }
}
