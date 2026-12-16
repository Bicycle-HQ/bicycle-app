import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Decide

/// Score is Jev's third primitive.
@Suite("Jev score answers and the turn program's questions")
struct JevScoreAnswerTests {

    static var wireScore: [String: Any] { [
        "type": "score", "score": 1.43, "confidence": 0.35,
        "legend": ["0": "low", "1": "middle", "2": "high"],
        "probabilities": ["0": 0.0, "1": 0.57, "2": 0.43],
    ] }

    @Test("a score answer parses its position, confidence and per-level probabilities")
    func parsesScore() throws {
        let score = try VoiceTurnAnswers.score("size", in: ["size": Self.wireScore])
        #expect(score.score == 1.43)
        #expect(score.confidence == 0.35)
        #expect(score.probabilities == [0: 0.0, 1: 0.57, 2: 0.43])
    }

    @Test("a score sent as an integer still parses")
    func parsesIntegerScore() throws {
        let score = try VoiceTurnAnswers.score("size", in: ["size": ["score": 3, "confidence": 1]])
        #expect(score.score == 3)
        #expect(score.confidence == 1)
        #expect(score.probabilities.isEmpty)
    }

    @Test("a missing or non-score answer throws, and the optional reader gives nil")
    func missingScore() {
        #expect(throws: VoiceTurnAnswers.ParseError.malformed("missing score size")) {
            try VoiceTurnAnswers.score("size", in: [:])
        }
        #expect(VoiceTurnAnswers.optionalScore("size", in: ["size": ["noul": 0.4]]) == nil)
        #expect(VoiceTurnAnswers.optionalScore("size", in: ["size": Self.wireScore])?.score == 1.43)
    }

    @Test("the call log writes a score answer as score=position@confidence")
    func callLogScore() {
        #expect(JevCallLog.answer(Self.wireScore) == "score=1.43@0.35")
    }

    static var turnQuestions: [String: Any] { JevAnswers.questions(for: JevAnswers.QuestionContext()) }

    @Test("the turn call asks the program's questions with the right types, answer_size with five ordered levels")
    func programQuestionShapes() throws {
        let all = Self.turnQuestions
        let questions = all.filter { ["turn_kind", "named_place", "collaborate_on_board", "answer_size"].contains($0.key) }
        #expect(questions.count == 4)

        let kind = try #require(questions["turn_kind"] as? [String: Any])
        #expect(kind["type"] as? String == "choice")
        #expect(Set((kind["criteria"] as? [String: String] ?? [:]).keys)
            .isSuperset(of: ["respond", "control", "do_work", "noise", "show"]))

        let place = try #require(questions["named_place"] as? [String: Any])
        #expect(place["type"] as? String == "choice")
        #expect(Set((place["criteria"] as? [String: String] ?? [:]).keys) == ["none", "whiteboard", "island"])

        let collaborate = try #require(questions["collaborate_on_board"] as? [String: Any])
        #expect(collaborate["type"] as? String == "noul")
        #expect(Set((collaborate["criteria"] as? [String: String] ?? [:]).keys) == ["true", "false"])

        let size = try #require(questions["answer_size"] as? [String: Any])
        #expect(size["type"] as? String == "score")
        let levels = try #require(size["criteria"] as? [String])
        #expect(levels.count == 5)
        #expect(levels.allSatisfy { !$0.isEmpty })
        for question in questions.values {
            #expect(((question as? [String: Any])?["instructions"] as? String)?.isEmpty == false)
        }
    }

    @Test("the program questions encode to the System One wire format")
    func programQuestionsEncode() throws {
        let endpoint = JevEndpoint(url: URL(string: "https://example.com/v1/systemone")!, model: "jev-latest",
                                   token: nil)
        let request = try SystemOneRoute.request(endpoint: endpoint, state: ["user_utterance": "hi"],
                                                 questions: Self.turnQuestions, timeout: 5)
        let body = try #require(request.httpBody)
        let root = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        let questions = try #require(root["questions"] as? [String: Any])
        let size = try #require(questions["answer_size"] as? [String: Any])
        #expect((size["criteria"] as? [String])?.count == 5)
    }

    @Test("the dev page lists a score question's levels in order, numbered from 1")
    func catalogEntryForScore() {
        let entry = TurnRouterQuestions.Entry(call: "Turn", when: "Every turn.", key: "answer_size",
                                              question: JevAnswers.answerSizeQuestion)
        #expect(entry.type == "score")
        #expect(entry.criteria.map(\.answer) == ["1", "2", "3", "4", "5"])
        #expect(entry.criteria.first?.meaning == (JevAnswers.answerSizeQuestion["criteria"] as? [String])?.first)
    }

    @Test("the new cut-offs ship at 0.6, 0.5 and 2.5, and are stored and read back")
    func newCutsStoreAndLoad() {
        let shipped = JevThresholds.shipped
        #expect(shipped.collaborateOnBoard == 0.6)
        #expect(shipped.choiceConfidenceFloor == 0.5)
        #expect(shipped.answerSizeIslandFrom == 2.5)

        var tuned = shipped
        tuned.collaborateOnBoard = 0.75
        tuned.choiceConfidenceFloor = 0.3
        tuned.answerSizeIslandFrom = 3.5
        let read = JevThresholds(rows: tuned.rows)
        #expect(read == tuned)
        #expect(JevThresholds.storageKeys.contains("devJev.answerSizeIslandFrom"))
        #expect(JevThresholds.storageKeys.contains("devJev.collaborateOnBoard"))
    }

    @Test("an answer-size cut outside 1 to 5 is clamped, and an unreadable one is the shipped value")
    func answerSizeCutBounds() {
        #expect(JevThresholds.shipped.settingAnswerSizeIslandFrom(9).answerSizeIslandFrom == 5)
        #expect(JevThresholds.shipped.settingAnswerSizeIslandFrom(0).answerSizeIslandFrom == 1)
        #expect(JevThresholds(rows: ["devJev.answerSizeIslandFrom": "seven"]).answerSizeIslandFrom == 2.5)
        #expect(JevThresholds(rows: ["devJev.answerSizeIslandFrom": "8"]).answerSizeIslandFrom == 2.5)
    }
}
