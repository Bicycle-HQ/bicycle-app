import Foundation
import Base

/// What each Jev call sends and how its reply is read. Every answerer (Jev, the person's endpoint, the voice-model fallback) is asked `JevAnswers`' questions and read by `JevAnswers(answers:)`.
public enum VoiceTurnAnswers {

    /// Jev's score primitive: `score` is the probability-weighted position, so it can land between levels. `probabilities` is keyed by level number.
    public struct Score: Sendable, Equatable {
        public let score: Double
        public let confidence: Double
        public let probabilities: [Int: Double]

        public init(score: Double, confidence: Double, probabilities: [Int: Double]) {
            self.score = score
            self.confidence = confidence
            self.probabilities = probabilities
        }
    }

    public enum ParseError: LocalizedError, Equatable {
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case let .malformed(detail): return "Malformed router response: \(detail)"
            }
        }
    }

    public static func fileScoringState(_ input: VoiceTurnRoutingInput) -> [String: Any] {
        var state: [String: Any] = ["files_in_play": filesState(input.filesInPlay)]
        if let reply = input.reply { state["voice_answer"] = reply }
        return state
    }

    public static func pendingOfferState(_ offer: VoicePendingOffer) -> [String: Any] {
        ["canvas_asked": offer.offer, "held_request": offer.brief]
    }

    // MARK: - Files in play

    /// The question key for the file at `index` in play: `file_F00_needed`.
    public static func fileKey(_ index: Int) -> String {
        String(format: "file_F%02d_needed", index)
    }

    /// The state entry naming each file in play, `F00`, `F01`, … in order.
    public static func filesState(_ files: [VoiceTurnRoutingInput.FileInPlay]) -> [String: Any] {
        var state: [String: Any] = [:]
        for (index, file) in files.enumerated() {
            state[String(format: "F%02d", index)] = ["path": file.path, "title": file.title]
        }
        return state
    }

    public static func fileQuestions(_ files: [VoiceTurnRoutingInput.FileInPlay]) -> [String: Any] {
        var questions: [String: Any] = [:]
        for index in files.indices {
            questions[fileKey(index)] = fileQuestion(id: String(format: "F%02d", index))
        }
        return questions
    }

    public static func fileQuestion(id: String) -> [String: Any] {
        [
            "type": "noul",
            "instructions": "Is the file files_in_play.\(id) still needed for where the conversation is going?",
            "criteria": [
                "true": "The conversation is about what this file covers, or is likely to come back to it next",
                "false": "The conversation has moved on from what this file covers",
            ],
        ]
    }

    // MARK: - Passages for the author (island plan C5)

    public static let passageLimit = VoiceTurnRoutingInput.passageLimit

    /// Never the reply: the call runs while the voice speaks.
    public static func passageScoringState(_ input: VoiceTurnRoutingInput) -> [String: Any] {
        var state = turnState(input)
        var passages: [String: Any] = [:]
        for (index, passage) in input.passages.prefix(passageLimit).enumerated() {
            passages[String(format: "P%02d", index)] = ["source": passage.source, "title": passage.title,
                                                        "text": passage.text]
        }
        state["knowledge_base_passages"] = passages
        return state
    }

    /// The question key for the passage at `index`: `passage_P00_needed`.
    public static func passageKey(_ index: Int) -> String {
        String(format: "passage_P%02d_needed", index)
    }

    /// One noul per passage, at most `passageLimit`.
    public static func passageQuestions(_ passages: [VoiceTurnRoutingInput.Passage]) -> [String: Any] {
        var questions: [String: Any] = [:]
        for index in passages.prefix(passageLimit).indices {
            let id = String(format: "P%02d", index)
            questions[passageKey(index)] = [
                "type": "noul",
                "instructions": "knowledge_base_passages.\(id): This passage is needed to answer the person's question.",
                "criteria": [
                    "true": "The answer needs what this passage says",
                    "false": "The answer does not need this passage",
                ],
            ] as [String: Any]
        }
        return questions
    }

    /// A passage with no answer is left out.
    public static func passageProbabilities(_ answers: [String: Any],
                                            passages: [VoiceTurnRoutingInput.Passage]) -> [String: Double] {
        var probabilities: [String: Double] = [:]
        for (index, passage) in passages.prefix(passageLimit).enumerated() {
            guard let answer = answers[passageKey(index)] as? [String: Any],
                  let value = (answer["noul"] as? Double) ?? (answer["noul"] as? NSNumber)?.doubleValue
            else { continue }
            probabilities[passage.id] = value
        }
        return probabilities
    }

    public static let fileKeyPattern = "file_F{nn}_needed"

    /// A file with no answer is left out, so it is not dropped.
    public static func fileProbabilities(_ answers: [String: Any],
                                         files: [VoiceTurnRoutingInput.FileInPlay]) -> [String: Double] {
        var probabilities: [String: Double] = [:]
        for (index, file) in files.enumerated() {
            guard let answer = answers[fileKey(index)] as? [String: Any],
                  let value = (answer["noul"] as? Double) ?? (answer["noul"] as? NSNumber)?.doubleValue
            else { continue }
            probabilities[file.id] = value
        }
        return probabilities
    }

    /// The fallback model sometimes wraps its object in prose or a code fence.
    public static func jsonObject(in text: String) throws -> [String: Any] {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"),
              let data = String(text[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw ParseError.malformed("fallback returned no JSON object") }
        return object
    }

    public static func noul(_ key: String, in answers: [String: Any]) throws -> Double {
        guard let answer = answers[key] as? [String: Any], let value = answer["noul"] as? Double
        else { throw ParseError.malformed("missing noul \(key)") }
        return value
    }

    public static func score(_ key: String, in answers: [String: Any]) throws -> Score {
        guard let answer = answers[key] as? [String: Any],
              let value = (answer["score"] as? NSNumber)?.doubleValue
        else { throw ParseError.malformed("missing score \(key)") }
        var probabilities: [Int: Double] = [:]
        for (level, probability) in answer["probabilities"] as? [String: Any] ?? [:] {
            if let level = Int(level), let probability = (probability as? NSNumber)?.doubleValue {
                probabilities[level] = probability
            }
        }
        return Score(score: value, confidence: (answer["confidence"] as? NSNumber)?.doubleValue ?? 0,
                     probabilities: probabilities)
    }

    public static func optionalScore(_ key: String, in answers: [String: Any]) -> Score? {
        try? score(key, in: answers)
    }

    /// Nothing that reaches it may fail a whole turn. `nil` is the absence of an answer.
    public static func optionalNoul(_ key: String, in answers: [String: Any]) -> Double? {
        try? noul(key, in: answers)
    }

    // MARK: - The turn call

    public static func turnState(_ input: VoiceTurnRoutingInput) -> [String: Any] {
        var state: [String: Any] = [
            "user_utterance": input.utterance,
            // Jev gets the same complete conversation and context as the voice model: clipped context breaks the redundancy judgment.
            "recent_conversation": input.messages.map { ["role": $0.role.rawValue, "text": $0.text] },
            "available_canvas_and_memory_context": input.availableContext,
        ]
        // Running tasks as a short named list; absent when nothing runs, so "no running task" is unambiguous.
        if let running = input.runningBackgroundTasks, !running.isEmpty {
            state["background_tasks_running_now"] = running
        }
        // The held offer, so `accepts_pending_offer` reads the reply against it. Absent when nothing is offered.
        if let offer = input.pendingOffer {
            state["pending_offer"] = pendingOfferState(offer)
        }
        if input.afterRecall { state["after_recall"] = true }
        return state
    }
    /// A separate state field, since Jev reads only `state` and `questions`.
    public static let partialTranscriptNote =
        "The person may not have finished. Answer from these words only, and say if the rest can change the answer."

    /// "partial" (with `transcript_note`) for early and pause calls, "final" for final and
    /// post-answer calls.
    public static func stamped(_ state: [String: Any], moment: JevCallMoment) -> [String: Any] {
        var state = state
        switch moment {
        case .early, .pause:
            state["transcript"] = "partial"
            state["transcript_note"] = partialTranscriptNote
        case .final, .explain, .post:
            state["transcript"] = "final"
            state["transcript_note"] = nil
        }
        return state
    }

    // MARK: - Round 2 (F6): the early, pause and post-answer calls

    /// Every call in a turn gets the same context.
    public static func earlyState(_ input: VoiceTurnRoutingInput) -> [String: Any] {
        turnState(input)
    }

    public static func postAnswerState(_ input: VoiceTurnRoutingInput) -> [String: Any] {
        var state = turnState(input)
        if let reply = input.reply { state["voice_answer"] = reply }
        return state
    }

    // MARK: - The one schema at each moment

    /// Through the one builder `QuestionContext(board:person:)`. With no board, no stand-in task is offered.
    public static func questionContext(for input: VoiceTurnRoutingInput) -> JevAnswers.QuestionContext {
        let board = input.board ?? Decide.BoardState(
            pendingOffer: input.pendingOffer.map { Decide.Offer(asked: $0.offer, brief: $0.brief) })
        var context = JevAnswers.QuestionContext(board: board, person: .localPerson,
                                                 asksBoardMemory: input.asksBoardMemory,
                                                 afterRecall: input.afterRecall, browsesWeb: input.browsesWeb)
        context.browsesWeb = input.browsesWeb
        return context
    }

    public static func questions(_ moment: JevCallMoment, for input: VoiceTurnRoutingInput) -> [String: Any] {
        switch moment {
        case .final, .pause:
            let context = questionContext(for: input)
            Trace.line("[canvas rank] which_action options moment=\(moment) shown=\(context.actionOptions.count)"
                       + " \(context.actionOptions.map(\.key).joined(separator: ","))"
                       + " live_loop_labels=\(context.liveLoop == nil ? "no" : "yes")"
                       + (input.operationID.map { " op=\($0.uuidString)" } ?? ""))
            return moment == .final ? JevAnswers.questions(for: context) : JevAnswers.pauseQuestions(for: context)
        case .early: return JevAnswers.earlyQuestions
        case .explain: return JevAnswers.explainQuestions
        case .post: return JevAnswers.postAnswerQuestions
        }
    }

    static let legacyTurnKinds = ["question_or_request": JevAnswers.TurnKind.respond.rawValue,
                                  "backchannel_or_noise": JevAnswers.TurnKind.noise.rawValue]

    /// Normalises fixed choice values (board keys only trimmed) and renames legacy `turn_kind`, so casing does not fail the call and mark the route down for 30 s. A bare value is wrapped by its key's type, confidence 0.
    public static func normalised(_ answers: [String: Any]) -> [String: Any] {
        var normalised = answers
        for (key, raw) in answers {
            if let bare = raw as? String {
                normalised[key] = ["choice": bare, "confidence": 0.0]
            } else if let bare = raw as? NSNumber, !JSONObjectValues.isBoolean(bare) {
                let field = key == JevAnswers.Key.answerSize.rawValue ? "score" : "noul"
                normalised[key] = [field: bare.doubleValue, "confidence": 0.0]
            }
        }
        for (key, raw) in normalised {
            guard var answer = raw as? [String: Any], let choice = answer["choice"] as? String else { continue }
            let trimmed = choice.trimmingCharacters(in: .whitespacesAndNewlines)
            var value: String
            if addressKeys.contains(key) {
                // A board key passes through as written; only the `none` sentinel is lower-cased.
                value = trimmed.lowercased() == "none" ? "none" : trimmed
            } else {
                value = normalisedChoice(trimmed)
            }
            if key == JevAnswers.Key.turnKind.rawValue { value = legacyTurnKinds[value] ?? value }
            answer["choice"] = value
            normalised[key] = answer
        }
        return normalised
    }

    /// Choices whose values are board keys; their case is kept so they still match the board.
    static let addressKeys: Set<String> = [JevAnswers.Key.target.rawValue,
                                           JevAnswers.Key.thingOnBoard.rawValue, JevAnswers.Key.openTask.rawValue,
                                           JevAnswers.Key.walkRoot.rawValue, JevAnswers.Key.gotoStep.rawValue,
                                           JevAnswers.Key.whichPart.rawValue, JevAnswers.Key.whichTask.rawValue]

    /// Board-key lookups compare both sides through this too.
    public static func normalisedChoice(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "-", with: "_")
    }

    public static let requiredTurnKeys: [JevAnswers.Key] = [.turnKind, .needsWork]

    /// A reply missing a required key is rejected, so the route is marked down and the fallback answers.
    public static func turnAnswers(_ answers: [String: Any]) throws -> JevAnswers {
        let read = JevAnswers(answers: normalised(answers))
        if read.turnKind == nil { throw ParseError.malformed("missing choice \(JevAnswers.Key.turnKind.rawValue)") }
        if read.needsWork == nil { throw ParseError.malformed("missing noul \(JevAnswers.Key.needsWork.rawValue)") }
        return read
    }

    // A small model copies these example values: an ordinary voice-answered turn. A choice with no example shows its `none` option.
    static let fallbackNoulExamples: [String: Double] = [
        JevAnswers.Key.requestIntelligible.rawValue: 1.0,
        JevAnswers.Key.taskSpecified.rawValue: 1.0,
        // Between the decline and accept cuts, so the offer stays held.
        JevAnswers.Key.acceptsPendingOffer.rawValue: 0.35,
    ]
    static let fallbackChoiceExamples: [String: String] = [
        JevAnswers.Key.turnKind.rawValue: JevAnswers.TurnKind.respond.rawValue,
        JevAnswers.Key.controlKind.rawValue: JevAnswers.ControlKind.none.rawValue,
        JevAnswers.Key.taskAction.rawValue: JevAnswers.TaskAction.new.rawValue,
        JevAnswers.Key.namedPlace.rawValue: JevAnswers.NamedPlace.none.rawValue,
        JevAnswers.Key.editMode.rawValue: JevAnswers.EditMode.dictate.rawValue,
        JevAnswers.Key.blockShape.rawValue: JevAnswers.BlockShape.keep.rawValue,
        JevAnswers.Key.answerShape.rawValue: JevAnswers.AnswerShape.prose.rawValue,
        JevAnswers.Key.contextCoverage.rawValue: JevAnswers.Coverage.complete.rawValue,
    ]

    /// Built from the questions it is sent with, so it asks exactly what Jev is asked.
    public static func fallbackInstructions(for questions: [String: Any]) -> String {
        let order = JevAnswers.Key.allCases.map(\.rawValue)
        let keys = questions.keys.sorted { a, b in
            ((order.firstIndex(of: a) ?? order.count), a) < ((order.firstIndex(of: b) ?? order.count), b)
        }
        var shape: [String] = []
        var lines: [String] = []
        for key in keys {
            guard let question = questions[key] as? [String: Any] else { continue }
            let type = question["type"] as? String ?? ""
            let instructions = question["instructions"] as? String ?? ""
            lines.append("\"\(key)\" (\(type)): \(instructions)")
            switch type {
            case "noul":
                shape.append("\"\(key)\":{\"noul\":\(fallbackNoulExamples[key] ?? 0.0)}")
                let criteria = question["criteria"] as? [String: String] ?? [:]
                for answer in ["true", "false"] {
                    if let meaning = criteria[answer] { lines.append("  \(answer): \(meaning)") }
                }
            case "choice":
                let criteria = question["criteria"] as? [String: String] ?? [:]
                let options = criteria.keys.sorted()
                let example = fallbackChoiceExamples[key].flatMap { criteria[$0] == nil ? nil : $0 }
                    ?? (criteria["none"] != nil ? "none" : options.first ?? "")
                shape.append("\"\(key)\":{\"choice\":\"\(example)\",\"confidence\":0.0}")
                for option in options { lines.append("  \(option): \(criteria[option] ?? "")") }
            case "score":
                shape.append("\"\(key)\":{\"score\":1.0,\"confidence\":0.0}")
                let levels = question["criteria"] as? [String] ?? []
                for (index, level) in levels.enumerated() { lines.append("  \(index): \(level)") }
            default:
                break
            }
        }
        return """
            You are Bicycle's silent turn router. Judge only the supplied state. Return one JSON object and no prose, \
            with one answer for every question below, keyed by its key. Your JSON MUST have this shape:
            {\(shape.joined(separator: ","))}
            A noul answer is the probability, from 0 to 1, that the answer is true. A choice answer names exactly one \
            listed option, with your confidence from 0 to 1. A score answer is a number from 0 to the last level's \
            number, which may fall between two levels, with your confidence from 0 to 1.

            """ + lines.joined(separator: "\n")
    }
}
