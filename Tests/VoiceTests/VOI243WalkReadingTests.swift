import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Compose

// "Can you walk me through the use of decision making models here?" walked the overview island from its
// header because Jev said respond + process + the island as target.

private let islandID = "answer-v15overview"

private let document = """
root = Card([header, overview, flow])
header = CardHeader("Canvas, ten thousand feet up", "")
overview = Prose("Canvas is a macOS voice workspace built around a board.", [])
flow = Flow(flowNodes, flowEdges, "One turn, end to end")
flowNodes = [mic]
mic = FlowNode("mic", "Mic", "")
flowEdges = []
"""

private func overviewBoard() -> Decide.BoardState {
    let object = CanvasObject(
        id: islandID, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
        label: "Canvas, ten thousand feet up", author: .model,
        island: .init(minimized: false, islandType: "openui",
                      document: IslandDocument(text: document, status: .complete,
                                               source: .authored(jobID: UUID(), model: "m"))))
    return AppBoardStateProvider.snapshot(objects: [object], islandInView: islandID, subjectIsland: islandID,
                                          openTasks: [], walks: WalkStacks())
}

private let island = Address(surface: islandID)
private let turn1 = "Can you walk me through the use of decision making models here?"
private let turn2 = "Can you help me understand how decision making is done?"

private func plan(_ text: String, _ answers: JevAnswers, anchors: [Address] = [],
                  board: Decide.BoardState = overviewBoard()) -> Decide.TurnPlan {
    let turn = Decide.Turn(id: UUID(), text: text, by: .localPerson, source: .speech, anchors: anchors,
                           at: Date(timeIntervalSince1970: 1))
    return Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, .shipped, channels: .shipped)
}

/// Respond, the island as target 0.52, thing_on_board none 0.68, answer_shape process.
private func v15Turn1(wantsWalk: Double? = nil, walkSubject: JevAnswers.Choice<String>? = nil,
                      oneReading: Double? = nil, subjectOnBoard: Double? = nil) -> JevAnswers {
    JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9), needsWork: 0.1,
               target: .init(island.optionKey, confidence: 0.52),
               thingOnBoard: .init(JevAnswers.noneKey, confidence: 0.68),
               answerSize: .init(score: 3, confidence: 0.8), answerShape: .init(.process, confidence: 0.8),
               contextCoverage: .init(.partial, confidence: 0.7),
               wantsWalk: wantsWalk, walkSubject: walkSubject,
               oneReading: oneReading.map { .init(score: $0, confidence: 0.8) }, subjectOnBoard: subjectOnBoard)
}

/// Respond, process, task_specified 0.35, coverage partial.
private func v15Turn2(oneReading: Double) -> JevAnswers {
    JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9), taskSpecified: 0.35,
               needsWork: 0.1, thingOnBoard: .init(JevAnswers.noneKey, confidence: 0.7),
               answerSize: .init(score: 3, confidence: 0.8), answerShape: .init(.process, confidence: 0.8),
               contextCoverage: .init(.partial, confidence: 0.7), wantsWalk: 0.3,
               oneReading: .init(score: oneReading, confidence: 0.8))
}

private func draws(_ plan: Decide.TurnPlan) -> Bool {
    plan.actions.contains { if case .draw = $0 { true } else { false } }
}

@Suite("VOI-243: walks need wants_walk; one_reading asks which")
struct VOI243WalkReadingTests {

    @Test("v15 turn 1: wants_walk 0.9, walk_subject not_on_board 0.7: no walk of the overview, a fresh explanation")
    func turn1NotOnBoard() {
        let p = plan(turn1, v15Turn1(wantsWalk: 0.9, walkSubject: .init(JevAnswers.notOnBoardKey, confidence: 0.7),
                                     oneReading: 3))
        #expect(p.walk?.root.surface != islandID)
        #expect(!p.actions.contains(.show(Address(surface: islandID, part: "header"))))
        #expect(draws(p), "a fresh process explanation on the whiteboard")
        #expect(p.reading == .clear)
    }

    @Test("v15 turn 1 with walk_subject the overview 0.78 but subject_on_board 0.25: explained fresh; 0.72 and 0.59 walks")
    func subjectOnBoardDecides() {
        let p = plan(turn1, v15Turn1(wantsWalk: 0.92, walkSubject: .init(island.optionKey, confidence: 0.78),
                                     oneReading: 3, subjectOnBoard: 0.25))
        #expect(p.walk?.root.surface != islandID)
        #expect(draws(p), "a fresh explanation")
        let walked = plan("Walk me through the overview step by step.",
                          v15Turn1(wantsWalk: 0.95, walkSubject: .init(island.optionKey, confidence: 0.72),
                                   oneReading: 3, subjectOnBoard: 0.59))
        #expect(walked.walk?.root == island)
        #expect(walked.voiceBudget == .walk)
    }

    @Test("walk me through this, with the island anchored, walks it")
    func anchoredWalks() {
        let answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(.respond, confidence: 0.9), needsWork: 0.1,
                                 answerShape: .init(.prose, confidence: 0.6), wantsWalk: 0.9,
                                 walkSubject: .init(island.optionKey, confidence: 0.4),
                                 oneReading: .init(score: 3, confidence: 0.9))
        let p = plan("Walk me through this.", answers, anchors: [island])
        #expect(p.walk?.root == island)
        #expect(p.voiceBudget == .walk)
    }

    @Test("wants_walk 0.2 with answer_shape process and the island as target starts no walk")
    func lowWantsWalkNoWalk() {
        var answers = v15Turn1(wantsWalk: 0.2, walkSubject: .init(island.optionKey, confidence: 0.9), oneReading: 3)
        answers.target = .init(island.optionKey, confidence: 0.9)
        let p = plan(turn1, answers)
        #expect(p.walk?.root.surface != islandID)
        #expect(p.voiceBudget != .walk)
    }

    @Test("v15 turn 2 with one_reading 1 asks which is meant: no draw, no island, no dispatch; 0 asks again")
    func turn2AsksWhich() {
        let p = plan(turn2, v15Turn2(oneReading: 1))
        #expect(p.voiceBudget == .askWhichMeant)
        #expect(p.actions.isEmpty)
        #expect(p.pieces.map(\.content) == [.voice])
        #expect(p.walk == nil)
        let again = plan(turn2, v15Turn2(oneReading: 0.2))
        #expect(again.voiceBudget == .askToRepeat)
        #expect(again.actions.isEmpty)
    }

    @Test("one_reading 2 draws, and the plan tells the voice to name its reading and never to say it is unsure")
    func turn2Level2Draws() {
        let board = overviewBoard()
        let p = plan(turn2, v15Turn2(oneReading: 2), board: board)
        #expect(draws(p))
        #expect(p.reading == .likely)
        let prompt = ReplyProcessor.voicePrompt(p, ran: p.actions, board: board, canRecall: false)
        #expect(prompt.contains(ReplyProcessor.sayReadingLine))
        #expect(prompt.contains(ReplyProcessor.neverUnsureLine))
        let clear = plan(turn2, v15Turn2(oneReading: 3), board: board)
        let clearPrompt = ReplyProcessor.voicePrompt(clear, ran: clear.actions, board: board, canRecall: false)
        #expect(!clearPrompt.contains(ReplyProcessor.sayReadingLine))
        #expect(clearPrompt.contains(ReplyProcessor.neverUnsureLine))
    }

    @Test("without the new answers (old route, timeout) turn 1 keeps today's behaviour: it walks the island")
    func missingAnswersOldBehaviour() {
        let p = plan(turn1, v15Turn1())
        #expect(p.walk?.root == island)
        #expect(p.reading == nil)
        let board = overviewBoard()
        let drawn = plan(turn2, JevAnswers(turnKind: .init(.respond, confidence: 0.9), needsWork: 0.1,
                                           thingOnBoard: .init(JevAnswers.noneKey, confidence: 0.7),
                                           answerShape: .init(.process, confidence: 0.8)), board: board)
        #expect(draws(drawn))
        let prompt = ReplyProcessor.voicePrompt(drawn, ran: drawn.actions, board: board, canRecall: false)
        #expect(!prompt.contains(ReplyProcessor.neverUnsureLine))
    }

    @Test("the three questions are asked and read back: wants_walk, walk_subject over the islands, one_reading")
    func questionsAndParsing() {
        let board = overviewBoard()
        let context = JevAnswers.QuestionContext(board: board, person: .localPerson)
        let questions = JevAnswers.questions(for: context)
        #expect(questions["wants_walk"] != nil)
        #expect(questions["one_reading"] != nil)
        #expect(questions["subject_on_board"] != nil)
        let subject = questions["walk_subject"] as? [String: Any]
        let criteria = subject?["criteria"] as? [String: String]
        #expect(criteria?[JevAnswers.notOnBoardKey] == "A topic, or a worked example of it, that is not on the board yet")
        #expect(criteria?[island.optionKey]?.contains("Holds:") == true)
        let parsed = JevAnswers(answers: [
            "wants_walk": ["noul": 0.9],
            "walk_subject": ["choice": "not_on_board", "confidence": 0.7,
                             "probabilities": ["not_on_board": 0.7, island.optionKey: 0.3]],
            "one_reading": ["score": 1.2, "confidence": 0.6, "probabilities": ["1": 0.8, "2": 0.2]],
        ])
        #expect(parsed.wantsWalk == 0.9)
        #expect(parsed.walkSubject == .init(JevAnswers.notOnBoardKey, confidence: 0.7))
        #expect(parsed.oneReading?.score == 1.2)
        let lines = parsed.probabilityLines("final")
        #expect(lines.contains { $0.contains("walk_subject") && $0.contains("not_on_board=0.7") })
        #expect(lines.contains { $0.contains("one_reading") && $0.contains("1=0.8") })
    }
}
