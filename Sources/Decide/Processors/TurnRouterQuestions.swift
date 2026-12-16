import Foundation
import Base
import KnowledgeBase

/// Built from the `JevAnswers` definitions, so the dev page cannot drift from what is sent.
public enum TurnRouterQuestions {

    /// A yes at `JevThresholds.needsBoardMemory` starts speculative RAG; also asked on the pause
    /// and final calls for the coverage gate.
    public static let needsBoardMemoryKey = JevAnswers.Key.needsBoardMemory.rawValue

    // MARK: - The list the dev page shows

    public struct Entry: Sendable, Equatable, Identifiable {
        public struct Criterion: Sendable, Equatable {
            public let answer: String
            public let meaning: String
        }

        public let call: String
        public let when: String
        /// Per-file and rerank questions show their pattern.
        public let key: String
        public let type: String
        public let instructions: String
        public let criteria: [Criterion]
        public let cuts: [JevThresholds.Cut]
        public let readsRelevanceFloor: Bool

        public var id: String { call + "/" + key + "/" + when }

        init(call: String, when: String, key: String, question: [String: Any],
             cuts: [JevThresholds.Cut] = [], readsRelevanceFloor: Bool = false) {
            self.call = call
            self.when = when
            self.key = key
            self.type = question["type"] as? String ?? ""
            self.instructions = question["instructions"] as? String ?? ""
            if let levels = question["criteria"] as? [String] {
                // A score's levels, in order, numbered from 1 as the program reads them.
                self.criteria = levels.enumerated().map { Criterion(answer: String($0.offset + 1), meaning: $0.element) }
            } else {
                let criteria = question["criteria"] as? [String: String] ?? [:]
                self.criteria = criteria.keys.sorted(by: Self.criterionOrder).map {
                    Criterion(answer: $0, meaning: criteria[$0] ?? "")
                }
            }
            self.cuts = cuts
            self.readsRelevanceFloor = readsRelevanceFloor
        }

        private static func criterionOrder(_ a: String, _ b: String) -> Bool {
            let rank = ["true": 0, "false": 1]
            return (rank[a] ?? 2, a) < (rank[b] ?? 2, b)
        }
    }

    static let cutsByKey: [String: [JevThresholds.Cut]] = [
        JevAnswers.Key.requestIntelligible.rawValue: [.requestIntelligible],
        JevAnswers.Key.turnKind.rawValue: [.choiceConfidenceFloor],
        JevAnswers.Key.needsWork.rawValue: [.backgroundWorkOffer, .backgroundWork],
        JevAnswers.Key.taskSpecified.rawValue: [.taskSpecified],
        JevAnswers.Key.taskAction.rawValue: [.continuesRunningTask, .stopsRunningTask, .stopsRunningTaskAsk,
                                             .runningTaskAct, .runningTaskAsk],
        JevAnswers.Key.acceptsPendingOffer.rawValue: [.acceptsPendingOffer, .declinesPendingOffer],
        JevAnswers.Key.needsBoardMemory.rawValue: [.needsBoardMemory, .aboutProjectAct, .aboutProjectAsk],
        JevAnswers.Key.explicitBackgroundAction.rawValue: [.explicitBackgroundAction],
        JevAnswers.Key.namedPlace.rawValue: [.choiceConfidenceFloor, .placeTieMargin, .placeTieCeiling, .islandTieMargin,
                                             .visualAct, .visualAsk, .islandAct, .islandAsk],
        JevAnswers.Key.followsUp.rawValue: [.followUpFloor, .islandTieMargin, .placeTieCeiling],
        JevAnswers.Key.namedFormat.rawValue: [.visualAct, .visualAsk],
        JevAnswers.Key.answerSize.rawValue: [.islandAct, .islandAsk],
        JevAnswers.Key.collaborateOnBoard.rawValue: [.collaborateOnBoard, .visualAct, .visualAsk],
        JevAnswers.Key.wantsWalk.rawValue: [.wantsWalk, .askDrawHigh, .askDrawLow],
        JevAnswers.Key.onDataStructure.rawValue: [.learnWhiteboard, .askDrawHigh, .askDrawLow],
        JevAnswers.Key.walkSubject.rawValue: [.walkSubject, .walkIslandAct, .walkIslandAsk],
        JevAnswers.Key.subjectOnBoard.rawValue: [.subjectOnBoard, .aboutProjectAct, .aboutProjectAsk, .walkIslandAct,
                                                 .walkIslandAsk],
        JevAnswers.Key.requestFinished.rawValue: [.requestFinished],
        JevAnswers.Key.detailedBrief.rawValue: [.detailedBrief],
        JevAnswers.Key.answerInContext.rawValue: [.answerInContext],
        JevAnswers.Key.thingOnBoard.rawValue: [.choiceConfidenceFloor],
        JevAnswers.Key.answerSource.rawValue: [.choiceConfidenceFloor],
        JevAnswers.Key.youCanChangeIt.rawValue: [.explainWayPlace],
        JevAnswers.Key.namedPicture.rawValue: [.namedPicture],
        JevAnswers.Key.drawingSpeech.rawValue: [.drawingSpeechReply],
        JevAnswers.Key.purpose.rawValue: [.frameAnswerSee],
        JevAnswers.Key.target.rawValue: [.codeMapFirst],
        JevAnswers.Key.changesProject.rawValue: [.changesProject],
        JevAnswers.Key.fidelity.rawValue: [.mockupFidelity],
        JevAnswers.Key.whichAction.rawValue: [.whichActionMargin, .workShareAsk, .workShareAct,
                                              .continuesRunningTask],
        JevAnswers.Key.whichTask.rawValue: [.whichTask, .runningTaskAct, .runningTaskAsk],
        JevAnswers.Key.wantsWebsite.rawValue: [.browserAct, .browserAsk],
        JevAnswers.Key.urlKnown.rawValue: [.browserAct, .browserAsk],
        JevAnswers.Key.bestRoute.rawValue: [.browserAct, .browserAsk],
        JevAnswers.Key.agentCanStart.rawValue: [.agentStartsAct, .agentStartsAsk],
        JevAnswers.Key.brainstormMove.rawValue: [.brainstormApprove, .loopAnswer, .loopSend],
        JevAnswers.Key.agentRunMove.rawValue: [.loopAnswer, .loopSend],
        JevAnswers.Key.saysWait.rawValue: [.loopWait],
        JevAnswers.Key.alsoSends.rawValue: [.loopSend],
        JevAnswers.Key.personAct.rawValue: [.personAct],
        JevAnswers.Key.answersQuestion.rawValue: [.loopAnswer],
        JevAnswers.Key.sameAnswer.rawValue: [.sameAnswer],
    ]

    public static var catalog: [Entry] {
        let order = JevAnswers.Key.allCases.map(\.rawValue)
        func entries(_ call: String, _ when: String, _ questions: [String: Any]) -> [Entry] {
            questions.keys.sorted { (order.firstIndex(of: $0) ?? order.count) < (order.firstIndex(of: $1) ?? order.count) }
                .compactMap { key in
                    (questions[key] as? [String: Any]).map {
                        Entry(call: call, when: when, key: key, question: $0, cuts: cutsByKey[key] ?? [])
                    }
                }
        }
        let plain = JevAnswers.questions(for: JevAnswers.QuestionContext())
        func only(_ context: JevAnswers.QuestionContext) -> [String: Any] {
            JevAnswers.questions(for: context).filter { plain[$0.key] == nil }
        }
        var every = plain
        // turn_kind lists edit only while a caret is active or a document is
        // on screen; the page shows every option.
        let key = JevAnswers.Key.turnKind.rawValue
        every[key] = JevAnswers.questions(for: .init(hasPendingOffer: true, caretActive: true))[key]
        let sample = [JevAnswers.Option(key: "{key}", label: "{label}")]
        var list = entries("Turn", "Every turn. turn_kind offers edit only while a text caret is active or a document is on screen; answer_to_offer names the held question while an offer is held; request_finished is never asked on a partial.", every)
        list += entries("Turn", "Only while Bicycle holds an offer it asked about.",
                        only(.init(hasPendingOffer: true)))
        list += entries("Turn", "Only while a background task is open; each open task is an option.",
                        only(.init(openTasks: sample)))
        list += entries("Turn", "Only when the board has places a turn can refer to; each place is an option.",
                        only(.init(places: sample)))
        list += entries("Turn", "Only while a step-by-step walk is open; each walk or step is an option.",
                        only(.init(walks: sample, walkSteps: sample)))
        list += entries("Turn", "Only while a text caret is in an editable block or a document is on screen.", only(.init(caretActive: true)))
        var work = JevAnswers.QuestionContext()
        work.mayBeWork = true
        list += entries("Turn", "Only when the turn could be work: not while a text caret takes dictation, Bicycle waits on a part choice, or a show walks into an island.", only(work))
        var kinds = JevAnswers.QuestionContext()
        kinds.documentKinds = sample
        list += entries("Turn", "Every turn while document kinds are registered; each kind is an option.", only(kinds))
        var skills = JevAnswers.QuestionContext()
        skills.presentationSkills = sample
        list += entries("Turn", "Every turn while a presentation skill other than general is registered; each skill is an option.", only(skills))
        var explaining = JevAnswers.QuestionContext()
        explaining.explanationOnBoard = true
        list += entries("Turn", "Only while a presentation skill island is on the board; with a skill island, explanation_feedback at or above its cut answers the reaction and stops the walk.", only(explaining))
        var drawing = JevAnswers.QuestionContext()
        drawing.drawingPeriod = true
        list += entries("Turn", "Only during a drawing period: from the person's first whiteboard edit until the wait after the last edit or speech runs out.",
                        only(drawing))
        var browser = JevAnswers.QuestionContext()
        browser.browsesWeb = true
        list += entries("Turn", "Only while Browse websites by voice (experimental) is on. The lowest of wants_website, url_known and best_route open_page decides whether Bicycle opens a browser tab, asks, or reads the turn as usual; wants_website and best_route operate_page decide whether an agent acts on the website.",
                        only(browser))
        var choices = JevAnswers.QuestionContext()
        choices.pendingChoices = sample
        list += entries("Turn", "Only while Bicycle asked which part of a document an edit goes into; each part it named is an option.",
                        only(choices).filter { $0.key == JevAnswers.Key.offerChoice.rawValue })
        list += entries("Turn", "Only on a show turn whose island is chosen: on the final call when the pause plan chose it, else in a call of their own. Each part of the island is an option.",
                        only(.init(partOptions: sample)))
        let recall = JevAnswers.questions(for: .init(afterRecall: true))
        list += entries("Turn", "Only on the second pass after a recall.", only(.init(afterRecall: true)))
        let coverage = JevAnswers.Key.contextCoverage.rawValue
        list += entries("Turn", "Only on the second pass after a recall, in place of the every-turn wording.",
                        [coverage: recall[coverage] as Any])
        list += entries("Turn, while you speak",
                        "Once your words so far reach six content words, or at your first pause when they never did, only while Decide while you speak is on.",
                        JevAnswers.earlyQuestions)
        list += entries("Explain facts",
                        "On every answer turn, once the turn call says it is one, beside the voice; the voice never waits for it.",
                        JevAnswers.explainQuestions)
        list += entries("After answer", "After each spoken answer, to decide whether to offer an agent.",
                        JevAnswers.postAnswerQuestions)
        var islands = JevAnswers.QuestionContext()
        islands.islands = sample
        list += entries("Turn", "Only when the board holds islands; each island is an option. On a new island nobody chose, an island at or above its cut is shown and answered from instead.",
                        only(islands))
        list.append(Entry(call: "Files", when: "After each reply, once per file in play.",
                          key: VoiceTurnAnswers.fileKeyPattern,
                          question: VoiceTurnAnswers.fileQuestion(id: "F{nn}"),
                          cuts: [.fileKeepAtLeast, .fileDropBelow]))
        list.append(Entry(call: "Rerank", when: "On each search while reranking is on, once per candidate.",
                          key: "D{nn}", question: JevRerankQuestion.question(id: "D{nn}"),
                          readsRelevanceFloor: true))
        return list
    }
}
