import Base
import Runtime
import Foundation

struct RatedChat: Sendable, Equatable {
    enum Source: String, Sendable { case jev, local }

    let digest: ChatDigest
    /// 0 to 1, by question key.
    let scores: [String: Double]
    let source: Source

    var total: Double {
        ChatReplayRating.questions.reduce(0) { sum, question in
            sum + (scores[question.key] ?? 0) * question.weight
        }
    }
}

enum ChatReplayRating {
    struct Question: Sendable {
        let key: String
        let instructions: String
        /// Lowest to highest; Jev answers with the level's index.
        let levels: [String]
        let weight: Double
    }

    /// `hard_to_see` counts double: one moment must suit a visual.
    static let questions: [Question] = [
        Question(key: "back_and_forth",
                 instructions: "Did the person correct the agent or ask again many times?",
                 levels: ["Never", "Once", "A few times", "Many times", "Most of the chat"], weight: 1),
        Question(key: "hard_to_see",
                 instructions: "Did the work have a structure, a flow, or a process that is hard to see in text?",
                 levels: ["None", "A little", "Some", "A clear one", "The whole chat is about one"], weight: 2),
        Question(key: "review",
                 instructions: "Did the person read a diff or a long output by hand?",
                 levels: ["Never", "Once, briefly", "A few times", "Often", "Most of the chat"], weight: 1),
        Question(key: "many_sources",
                 instructions: "Did the person pull facts from many files, tools, or tabs?",
                 levels: ["One source", "Two or three", "Several", "Many", "A great many"], weight: 1),
        Question(key: "decision",
                 instructions: "Did the person compare options and choose one?",
                 levels: ["No", "A small choice", "One real choice", "Several choices", "The chat is a decision"],
                 weight: 1),
    ]

    static let timeout: TimeInterval = 5

    static var questionsObject: [String: Any] {
        Dictionary(uniqueKeysWithValues: questions.map { question in
            (question.key, ["type": "score", "instructions": question.instructions,
                            "criteria": question.levels] as [String: Any])
        })
    }

    static func state(for digest: ChatDigest) -> [String: Any] {
        [
            "task": "Rate this past chat between a person and their coding agent. A higher score means the chat "
                + "would gain more from a shared board: islands, diagrams and walks instead of a terminal.",
            "person_turns": digest.personTurnCount,
            "files_touched": digest.files.count,
            "changes_written": digest.patchCount,
            "chat": digest.text,
        ]
    }

    /// Jev when System One answers, else the local heuristic for all of them.
    static func rate(_ digests: [ChatDigest]) async -> [RatedChat] {
        guard !digests.isEmpty else { return [] }
        guard let endpoint = SystemOneConfiguration.current.resolvedEndpoint else {
            Trace.line("chat replay rating fallback reason=system-one-not-configured")
            return digests.map(local)
        }
        let answers = await withTaskGroup(of: (Int, [String: Double]?).self) { group in
            for (index, digest) in digests.enumerated() {
                group.addTask { (index, await ask(endpoint: endpoint, digest: digest)) }
            }
            var collected = [[String: Double]?](repeating: nil, count: digests.count)
            for await (index, scores) in group { collected[index] = scores }
            return collected
        }
        guard answers.contains(where: { $0 != nil }) else {
            Trace.line("chat replay rating fallback reason=every-call-failed")
            return digests.map(local)
        }
        let rated = zip(digests, answers).map { digest, scores in
            RatedChat(digest: digest, scores: scores ?? [:], source: .jev)
        }
        for chat in rated { trace(chat) }
        return rated
    }

    /// A tie goes to the newer chat.
    static func pick(_ rated: [RatedChat]) -> RatedChat? {
        rated.max { lhs, rhs in
            lhs.total == rhs.total ? lhs.digest.startedAt < rhs.digest.startedAt : lhs.total < rhs.total
        }
    }

    static func local(_ digest: ChatDigest) -> RatedChat {
        let scores: [String: Double] = [
            "back_and_forth": min(1, Double(digest.personTurnCount) / 20),
            "review": min(1, Double(digest.patchCount) / 6),
            "many_sources": min(1, Double(digest.files.count) / 12),
            "hard_to_see": 0,
            "decision": 0,
        ]
        let chat = RatedChat(digest: digest, scores: scores, source: .local)
        trace(chat)
        return chat
    }

    private static func trace(_ chat: RatedChat) {
        let scores = questions.map { "\($0.key)=\(String(format: "%.2f", chat.scores[$0.key] ?? -1))" }
            .joined(separator: " ")
        Trace.line("chat replay rating session=\(chat.digest.sessionID) source=\(chat.source.rawValue) \(scores)"
                   + " total=\(String(format: "%.2f", chat.total))")
    }

    private static func ask(endpoint: JevEndpoint, digest: ChatDigest) async -> [String: Double]? {
        do {
            let request = try SystemOneRoute.request(endpoint: endpoint, state: state(for: digest),
                                                     questions: questionsObject, timeout: timeout)
            let traceID = ModelTrace.request(component: "jev.chat_replay", request: request)
            do {
                let (data, response) = try await BicycleAuthorization.data(for: request)
                ModelTrace.response(traceID, status: (response as? HTTPURLResponse)?.statusCode, body: data)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw SystemOneFailure.badStatus((response as? HTTPURLResponse)?.statusCode ?? 0, "")
                }
                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let answers = root["answers"] as? [String: Any]
                else { throw SystemOneFailure.malformed("missing answers") }
                ModelTrace.event(traceID, stage: "decision", data: answers)
                ModelTrace.finish(traceID)
                return scores(from: answers)
            } catch {
                ModelTrace.finish(traceID, error: error.localizedDescription)
                throw error
            }
        } catch {
            Trace.line("chat replay rating failed session=\(digest.sessionID) detail=\(error.localizedDescription)")
            return nil
        }
    }

    /// A question with no readable score is left out, so it counts as 0.
    static func scores(from answers: [String: Any]) -> [String: Double] {
        var scores: [String: Double] = [:]
        for question in questions {
            guard let answer = answers[question.key] as? [String: Any],
                  let value = (answer["score"] as? NSNumber)?.doubleValue else { continue }
            let top = Double(max(1, question.levels.count - 1))
            scores[question.key] = min(1, max(0, value / top))
        }
        return scores
    }
}
