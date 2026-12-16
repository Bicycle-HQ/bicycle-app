import Foundation

// Reads each new frontier question against the request and earlier answers by meaning (J1), so a decided
// question goes to Left to the builder. Two Jev questions in one call: `request_answers` and `decided_by`.
// `Reading.drops` is the one rule that drops (J4).

public enum BrainstormDecided {

    public static let key = "decided_by"
    public static let noneOption = "none"
    public static let requestKey = "request_answers"
    /// `decided_by` on a Left to the builder item the request decides.
    public static let requestDecider = "request"

    public struct Candidate: Sendable, Equatable {
        /// Place in the plan's frontier.
        public var index: Int
        public var id: String
        public var ask: String
        public var recommended: String
        public var options: [String]

        public init(index: Int, id: String, ask: String, recommended: String, options: [String]) {
            self.index = index
            self.id = id.isEmpty ? "#\(index)" : id
            self.ask = ask
            self.recommended = recommended
            self.options = options
        }
    }

    /// What `session.apply(plan:)` would add and the voice would ask. Never the approach question.
    public static func candidates(plan: [String: Any], session: BrainstormSession) -> [Candidate] {
        func text(_ value: Any?) -> String {
            ((value as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let known = Set(session.questions.map(\.id))
        let onCard = Set(session.questions.map { BrainstormSession.fold($0.ask) }
                         + session.leftToBuilder.map { BrainstormSession.fold($0.detail) })
        return ((plan["frontier"] as? [[String: Any]]) ?? []).enumerated().compactMap { index, item in
            let id = text(item["id"])
            let ask = text(item["ask"])
            let recommended = text(item["recommended"])
            guard !ask.isEmpty, !recommended.isEmpty, id != BrainstormSession.approachQuestionID,
                  !known.contains(id), !onCard.contains(BrainstormSession.fold(ask)),
                  text(item["owner"]) != "agent", (item["changes_build"] as? Bool) ?? true else { return nil }
            let options = LoopOption.parse(item["options"]).map(\.title)
            return Candidate(index: index, id: id, ask: ask, recommended: recommended, options: options)
        }
    }

    /// Answered questions and Bicycle's picks, the approach included. Found facts are not answers.
    public static func answered(_ session: BrainstormSession) -> [LoopQuestion] {
        session.answeredQuestions.filter { $0.answeredBy != "found" }
    }

    /// `decided_by` is asked only when an answer or the person's words exist. The noul is always asked.
    public static func applies(_ session: BrainstormSession) -> Bool {
        !answered(session).isEmpty || !personWords(session).isEmpty
    }

    public static func optionKey(_ question: LoopQuestion) -> String { "answer_" + question.id }

    static func personWords(_ session: BrainstormSession) -> [String] {
        (session.whySaid.isEmpty ? [] : [session.whySaid]) + session.stated.filter { $0.by == "person" }.map(\.what)
    }

    /// TypeSafe's human test: a person could answer from this alone.
    public static func state(_ candidate: Candidate, session: BrainstormSession) -> [String: Any] {
        var state: [String: Any] = [
            "request": session.request,
            "new_question": [
                "ask": candidate.ask,
                "options": candidate.options,
                "recommended_answer": candidate.recommended,
            ] as [String: Any],
        ]
        let earlier = answered(session)
        if !earlier.isEmpty {
            state["earlier_answers"] = earlier.map { question -> [String: Any] in
                ["question": question.ask, "answer": question.answer ?? "", "how": question.howSettled]
            }
        }
        if !session.saidBack.isEmpty { state["what_the_person_wants"] = session.saidBack }
        if let picked = session.picked {
            state["picked_approach"] = ["title": picked.title, "summary": picked.summary]
        }
        let words = personWords(session)
        if !words.isEmpty { state["person_words"] = words }
        return state
    }

    public static func questions(_ candidate: Candidate, session: BrainstormSession) -> [String: Any] {
        var out = requestQuestion
        if applies(session) {
            for (key, value) in decidedByQuestion(candidate, session: session) { out[key] = value }
        }
        return out
    }

    public static var requestQuestion: [String: Any] { [requestKey: [
        "type": "noul",
        "instructions": "Does the request already answer new_question?",
        "criteria": [
            "true": "The request already says the answer to new_question, or the recommended answer only repeats"
                + " what the request says. For example, the request says \"let the user paste a Git URL to start"
                + " a folder\", and new_question asks what the new folder is for.",
            "false": "The request does not say the answer to new_question. The person still has a real choice."
                + " For example, the request says \"let the user paste a Git URL to start a folder\", and"
                + " new_question asks where the clone goes or what happens when the clone fails.",
        ],
    ] as [String: Any]] }

    /// One option per earlier answer, one for the person's words when any, and `none`.
    static func decidedByQuestion(_ candidate: Candidate, session: BrainstormSession) -> [String: Any] {
        var criteria: [String: String] = [:]
        for question in answered(session) {
            criteria[optionKey(question)] = "The answer to \"\(question.ask)\" is \"\(question.answer ?? "")\"."
                + " That answer already settles the new question: asking it gives the person no new choice."
        }
        if !personWords(session).isEmpty {
            criteria["person_words"] = "The person's own words in person_words already settle the new question."
        }
        criteria[noneOption] = "No earlier answer, picked approach or word of the person settles the new question."
            + " The person still has a real choice to make."
        return [key: [
            "type": "choice",
            "instructions": "Which earlier answer already decides the answer to new_question?",
            "criteria": criteria,
        ] as [String: Any]]
    }

    /// Jev's option probabilities (J2), or none.
    public struct Reading: Sendable, Equatable {
        public var candidate: Candidate
        /// `nil` when not asked or not answered.
        public var probabilities: [String: Double]?
        /// P(true) of `request_answers`; `nil` when not answered.
        public var requestAnswered: Double?
        public var version: String
        public var failure: String?

        public init(candidate: Candidate, probabilities: [String: Double]?, requestAnswered: Double? = nil,
                    version: String, failure: String? = nil) {
            self.candidate = candidate
            self.probabilities = probabilities
            self.requestAnswered = requestAnswered
            self.version = version
            self.failure = failure
        }

        public var unanswered: Bool { probabilities == nil && requestAnswered == nil }

        public var pDecided: Double? {
            probabilities.map { 1 - ($0[BrainstormDecided.noneOption] ?? 0) }
        }

        /// The strongest option other than none.
        public var decidedBy: (option: String, probability: Double)? {
            probabilities?.filter { $0.key != BrainstormDecided.noneOption }
                .max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }
                .map { ($0.key, $0.value) }
        }

        public func requestDrops(requestCut: Double) -> Bool { (requestAnswered ?? 0) >= requestCut }

        public func answerDrops(cut: Double) -> Bool { (pDecided ?? 0) >= cut }

        /// The one drop rule (J4): either answer at its own cut. With no answer it stays (fail open).
        public func drops(cut: Double, requestCut: Double) -> Bool {
            requestDrops(requestCut: requestCut) || answerDrops(cut: cut)
        }

        public func line(cut: Double, requestCut: Double) -> String {
            let shown = probabilities.map { all in
                all.sorted { $0.key < $1.key }.map { "\($0.key):" + String(format: "%.2f", $0.value) }
                    .joined(separator: ",")
            } ?? "unanswered"
            let by = requestDrops(requestCut: requestCut) ? "request" : "answer"
            let outcome = unanswered ? "kept reason=no-answer(\(failure ?? "none"))"
                : drops(cut: cut, requestCut: requestCut) ? "dropped-to-builder by=\(by)" : "kept"
            return "[canvas brainstorm-decided] question=\(candidate.id) ask=\"\(candidate.ask)\""
                + " request_answers=" + (requestAnswered.map { String(format: "%.2f", $0) } ?? "unanswered")
                + " request_cut=\(requestCut) probabilities=\(shown)"
                + " p_decided=" + (pDecided.map { String(format: "%.2f", $0) } ?? "unanswered")
                + " top=" + (decidedBy.map { "\($0.option)@" + String(format: "%.2f", $0.probability) } ?? "none")
                + " cut=\(cut) version=\(version) outcome=\(outcome)"
        }

        /// The request comes first when it clears its cut.
        public func leftItem(requestCut: Double) -> BrainstormSession.LeftItem {
            let by = requestDrops(requestCut: requestCut) ? BrainstormDecided.requestDecider : decidedBy?.option ?? ""
            return .init(detail: candidate.ask, choice: candidate.recommended,
                         decidedBy: by.hasPrefix("answer_") ? String(by.dropFirst("answer_".count)) : by)
        }
    }

    public static func requestAnswered(_ answers: [String: Any]) -> Double? {
        guard let answer = answers[requestKey] as? [String: Any] else { return nil }
        return (answer["noul"] as? Double) ?? (answer["noul"] as? NSNumber)?.doubleValue
    }

    public static func probabilities(_ answers: [String: Any]) -> [String: Double]? {
        guard let answer = answers[key] as? [String: Any],
              let raw = answer["probabilities"] as? [String: Any], !raw.isEmpty else { return nil }
        var out: [String: Double] = [:]
        for (option, value) in raw {
            if let number = value as? NSNumber { out[option] = number.doubleValue }
        }
        return out.isEmpty ? nil : out
    }

    public static func removing(_ dropped: Set<Int>, from plan: [String: Any]) -> [String: Any] {
        guard !dropped.isEmpty, let frontier = plan["frontier"] as? [[String: Any]] else { return plan }
        var out = plan
        out["frontier"] = frontier.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        return out
    }
}
