import Base
import Foundation

// A pack with `stored_answers` gets first-layer answers to its island's questions from the deep run; a click shows one at once as an `ask-<n>` section with a "Go deeper" button, with no model turn.

extension FollowUpDriver {
    /// Never matches a stored question, so its click always reaches the conversation.
    static func goDeeperMessage(_ question: String) -> String { "Go deeper: " + question }

    /// Returns whether it was shown; `false` sends the click on as a turn.
    func serveStoredAnswer(boardID: UUID, islandID: String, question: String) -> Bool {
        guard let skill = storedAnswersSkill(boardID: boardID) else { return false }
        let key = PlanFieldBlocks.questionKey(question)
        guard !key.isEmpty else { return false }
        let tag = String(key.prefix(48))
        guard let item = storedQuestion(key, boardID: boardID),
              let answer = (item["answer"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !answer.isEmpty else {
            trace("question answer served stored=no id=\(islandID) skill=\(skill.tag) question=\(tag)")
            return false
        }
        guard let coordinator = registry.surface(for: boardID),
              let document = coordinator.document[islandID]?.island?.document else {
            trace("question answer served stored=no id=\(islandID) skill=\(skill.tag) question=\(tag)"
                  + " reason=island has no document")
            return false
        }
        // A second click on the same question finds its section in place.
        if let section = storedAnswerSections[storedAnswerKey(islandID, key)],
           document.text.contains("Part(\"\(section)\"") {
            trace("question answer served stored=yes id=\(islandID) section=\(section) reused=yes question=\(tag)")
            return true
        }
        let numbers = document.text.components(separatedBy: "Part(\"ask-").dropFirst()
            .compactMap { Int($0.prefix { $0.isNumber }) }
        let section = "ask-\((numbers.max() ?? 0) + 1)"
        let title = (item["answer_title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var written = SourceAnswerText(title: title.isEmpty ? "From the source" : title, answer: answer, steps: [],
                                       labels: [], checks: .off, model: "deep-run", ms: 0, failures: [])
        written.actionLabel = "Go deeper"
        written.actionMessage = Self.goDeeperMessage(question)
        _ = coordinator.updateDocument(islandID: islandID, journal: true, title: nil) { document in
            document.text = written.inserting(section: section, into: document.text)
        }
        storedAnswerSections[storedAnswerKey(islandID, key)] = section
        trace("question answer served stored=yes id=\(islandID) section=\(section) skill=\(skill.tag)"
              + " chars=\(answer.count) layer=\(item["layer"] as? String ?? "none") question=\(tag)")
        return true
    }

    /// The board's skill context, else its deep result's skill, else a working deep run's skill.
    func storedAnswersSkill(boardID: UUID) -> PresentationSkill? {
        let skills = PresentationSkillRegistry.shared
        let candidates = [skills.boardContext(boardID)?.skill, skills.deepResult(board: boardID)?.plan.skill]
            + deepRuns.values.filter { $0.boardID == boardID }.map { Optional($0.skill) }
        return candidates.compactMap { $0 }.first { $0.presentation.storedAnswers }
    }

    /// From the newest place that has one: a working deep run, the deep result, then the plan.
    func storedQuestion(_ key: String, boardID: UUID) -> [String: Any]? {
        let skills = PresentationSkillRegistry.shared
        var sources: [String] = deepRuns.values.filter { $0.boardID == boardID }
            .compactMap { $0.kept["questions"].map { "{\"questions\": \($0)}" } }
        if let plan = skills.deepResult(board: boardID)?.plan.json { sources.append(plan) }
        if let plan = skills.boardContext(boardID)?.plan?.json { sources.append(plan) }
        for json in sources {
            guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any],
                  let items = object["questions"] as? [[String: Any]] else { continue }
            if let item = items.first(where: { item in
                guard let question = item["question"] as? String,
                      PlanFieldBlocks.questionKey(question) == key else { return false }
                return PlanFieldBlocks.hasContent(item["answer"] ?? NSNull())
            }) {
                return item
            }
        }
        return nil
    }

    func storedAnswerKey(_ islandID: String, _ key: String) -> String { islandID + "\n" + key }
}
