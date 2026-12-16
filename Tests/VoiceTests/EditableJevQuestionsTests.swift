import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import KnowledgeBase

@Suite("Jev questions for editable components")
struct EditableJevQuestionsTests {
    static let target = Decide.BoardState.EditableSurface(
        surface: "doc-1", kindID: "brief", title: "Offline sync",
        blocks: [.init(key: "b-ctx", label: "Context: Boards save through the journal."),
                 .init(key: "b-done", label: "Done when: A board edited offline…")],
        lastEdited: nil, sendable: true, sent: false)

    static func board(focus: Bool = false, caret: Address? = nil) -> Decide.BoardState {
        var board = Decide.BoardState(caret: caret)
        board.editables = [target]
        board.writingFocus = focus ? "doc-1" : nil
        return board
    }

    static func criteria(_ questions: [String: Any], _ key: String) -> [String: String]? {
        (questions[key] as? [String: Any])?["criteria"] as? [String: String]
    }

    @Test("edit and edit_mode are offered when a component is on screen with no caret, and not without one")
    func editOnScreen() throws {
        let on = JevAnswers.questions(for: JevAnswers.QuestionContext(board: Self.board(), person: .localPerson))
        #expect(Self.criteria(on, "turn_kind")?["edit"] != nil)
        #expect(on["edit_mode"] != nil)
        let off = JevAnswers.questions(for: JevAnswers.QuestionContext(board: .empty, person: .localPerson))
        #expect(Self.criteria(off, "turn_kind")?["edit"] == nil)
    }

    @Test("which_part lists the edit target's blocks")
    func whichPartOverBlocks() throws {
        let questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: Self.board(focus: true), person: .localPerson))
        #expect(Self.criteria(questions, "which_part")?.keys.sorted() == ["b-ctx", "b-done"])
    }

    @Test("control_kind offers undo and done_writing; document_kind lists kinds and none")
    func controlAndKinds() throws {
        let questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: Self.board(), person: .localPerson))
        let control = try #require(Self.criteria(questions, "control_kind"))
        #expect(control["undo"] != nil && control["done_writing"] != nil)
        #expect(Self.criteria(questions, "document_kind")?.keys.sorted() == ["blog_post", "brief", "none", "note", "tweet"])
    }

    @Test("a held part choice asks offer_choice over its options")
    func pendingChoice() throws {
        var board = Self.board()
        board.pendingOffer = Decide.Offer(asked: "Context or Done when?",
            kind: .choosePart(surface: "doc-1", options: Self.target.blocks, words: "it has to be fast", mode: .dictate))
        let questions = JevAnswers.questions(for: JevAnswers.QuestionContext(board: board, person: .localPerson))
        #expect(Self.criteria(questions, "offer_choice")?.keys.sorted() == ["b-ctx", "b-done", "none"])
    }

    @Test("answers parse document_kind and offer_choice; none is no answer")
    func parse() {
        let answers = JevAnswers(answers: [
            "document_kind": ["choice": "brief", "confidence": 0.9],
            "offer_choice": ["choice": "none", "confidence": 0.8],
            "control_kind": ["choice": "undo", "confidence": 0.95],
        ])
        #expect(answers.documentKind == JevAnswers.Choice("brief", confidence: 0.9))
        #expect(answers.offerChoice == nil)
        #expect(answers.controlKind?.value == .undo)
    }

    @Test("the edit part cut-off ships at 0.6 and comes through JevThresholds")
    func threshold() {
        #expect(Decide.Thresholds.shipped.editPartConfidence == 0.6)
        #expect(JevThresholds.shipped.editPartConfidence == 0.6)
    }
}
