import Foundation
import Testing
@testable import Base
@testable import Decide

// Copied from `DecideRulesTests` (where they are static members), with the answer fields the editable document added.

private let ladderTurnID = UUID(uuidString: "12345678-0000-0000-0000-000000000000")!

private func answers(kind: JevAnswers.TurnKind? = .respond, kindConfidence: Double = 0.9,
                     intelligible: Double? = 0.95, control: JevAnswers.ControlKind? = nil,
                     walkRoot: String? = nil, gotoStep: String? = nil, openTask: String? = nil,
                     taskAction: JevAnswers.TaskAction? = nil, taskActionConfidence: Double = 0.9,
                     taskSpecified: Double? = nil, needsWork: Double? = nil, target: String? = nil,
                     place: JevAnswers.NamedPlace? = nil, placeConfidence: Double = 0.9,
                     editMode: JevAnswers.EditMode? = nil, collaborate: Double? = nil, size: Double? = nil,
                     shape: JevAnswers.AnswerShape? = nil, accepts: Double? = nil,
                     coverage: JevAnswers.Coverage? = .complete, explicit: Double? = nil,
                     namesPart: Double? = nil, whichPart: String? = nil, whichPartConfidence: Double = 0.9,
                     documentKind: String? = nil, offerChoice: String? = nil) -> JevAnswers {
    JevAnswers(requestIntelligible: intelligible,
               turnKind: kind.map { JevAnswers.Choice($0, confidence: kindConfidence) },
               controlKind: control.map { JevAnswers.Choice($0, confidence: 0.9) },
               walkRoot: walkRoot.map { JevAnswers.Choice($0, confidence: 0.9) },
               gotoStep: gotoStep.map { JevAnswers.Choice($0, confidence: 0.9) },
               openTask: openTask.map { JevAnswers.Choice($0, confidence: 0.9) },
               taskAction: taskAction.map { JevAnswers.Choice($0, confidence: taskActionConfidence) },
               taskSpecified: taskSpecified, needsWork: needsWork,
               target: target.map { JevAnswers.Choice($0, confidence: 0.9) },
               namedPlace: place.map { JevAnswers.Choice($0, confidence: placeConfidence) },
               editMode: editMode.map { JevAnswers.Choice($0, confidence: 0.9) },
               collaborateOnBoard: collaborate,
               answerSize: size.map { JevAnswers.Score(score: $0, confidence: 0.9) },
               answerShape: shape.map { JevAnswers.Choice($0, confidence: 0.9) },
               acceptsPendingOffer: accepts,
               contextCoverage: coverage.map { JevAnswers.Choice($0, confidence: 0.9) },
               explicitBackgroundAction: explicit, namesPart: namesPart,
               whichPart: whichPart.map { JevAnswers.Choice($0, confidence: whichPartConfidence) },
               documentKind: documentKind.map { JevAnswers.Choice($0, confidence: 0.9) },
               offerChoice: offerChoice.map { JevAnswers.Choice($0, confidence: 0.9) })
}

private func plan(_ text: String, _ answers: JevAnswers?, board: Decide.BoardState = .empty,
                  t: Decide.Thresholds = .shipped, channels: Decide.ChannelRegistry = .shipped,
                  anchors: [Address] = [], by person: Patch.Actor = .localPerson,
                  source: Decide.TurnSource = .speech, moment: Decide.PlanSource = .final,
                  previous: Decide.TurnPlan? = nil) -> Decide.TurnPlan {
    let turn = Decide.Turn(id: ladderTurnID, text: text, by: person, source: source, anchors: anchors,
                           at: Date(timeIntervalSince1970: 1))
    return Decide.plan(.turn(turn, answers, moment: moment, previous: previous), board, t, channels: channels)
}

@Suite("Edit address ladder")
struct EditAddressLadderTests {
    typealias Board = Decide.BoardState
    static let surface = Board.EditableSurface(surface: "doc-1", kindID: "brief", title: "Offline sync",
        blocks: [.init(key: "b-ctx", label: "Context: Boards save."), .init(key: "b-done", label: "Done when: Tests pass.")],
        lastEdited: nil, sendable: true, sent: false)
    static func board(caret: String? = nil, highlight: String? = nil, lastEdited: String? = nil, focus: Bool = true) -> Board {
        var board = Board(caret: caret.map { Address(surface: "doc-1", part: $0) })
        var s = surface; s.lastEdited = lastEdited
        board.editables = [s]
        board.writingFocus = focus ? "doc-1" : nil
        board.highlight = highlight.map { _ in Address(surface: "doc-1", part: "b-ctx") }
        board.highlightText = highlight
        return board
    }

    @Test("naming an option answers the held choice with the held words, with no accepts_pending_offer")
    func answersChoice() {
        var board = Self.board()
        board.pendingOffer = Decide.Offer(asked: "Context or Done when?",
            kind: .choosePart(surface: "doc-1", options: Self.surface.blocks, words: "add that it has to be fast", mode: .dictate))
        var a = JevAnswers(turnKind: .init(.answerToOffer, confidence: 0.9))
        a.offerChoice = .init("b-ctx", confidence: 0.9)
        let p = plan("Context.", a, board: board)
        #expect(p.intent == .edit(Address(surface: "doc-1", part: "b-ctx"), .dictate))
        #expect(p.editWords == "add that it has to be fast")
    }

    @Test("undo that is an undo of the focused document's newest change")
    func undo() {
        var a = JevAnswers(turnKind: .init(.control, confidence: 0.9))
        a.controlKind = .init(.undo, confidence: 0.9)
        #expect(plan("undo that", a, board: Self.board()).intent == .undo(Address(surface: "doc-1")))
    }

    @Test("done with the brief ends writing focus")
    func done() {
        var a = JevAnswers(turnKind: .init(.control, confidence: 0.9))
        a.controlKind = .init(.doneWriting, confidence: 0.9)
        #expect(plan("done with the brief", a, board: Self.board()).intent == .endFocus("doc-1"))
    }

}
