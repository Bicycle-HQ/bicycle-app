import Foundation
import Base

/// No language model: cancelling the wrong task is worse than asking. Tasks arrive newest first, which ordinals rely on.
public enum BackgroundTaskTargetResolver {
    public struct Task: Sendable, Equatable, Identifiable {
        public let id: UUID
        public let brief: String
        public let harness: LookupVerb
        public let model: String?
        public let reasoning: ReasoningEffort

        public init(
            id: UUID,
            brief: String,
            harness: LookupVerb,
            model: String? = nil,
            reasoning: ReasoningEffort = .modelDefault
        ) {
            self.id = id
            self.brief = brief
            self.harness = harness
            self.model = model
            self.reasoning = reasoning
        }

        /// Includes the route so "the Claude task" never resolves to a Codex task.
        public var clarificationLabel: String {
            let route = [HarnessRoster.current.displayName(for: harness), model, reasoning.displayName]
                .compactMap { $0 }
                .joined(separator: ", ")
            return "\(route): \(brief.prefix(72))"
        }
    }

    public enum Resolution: Sendable, Equatable {
        case one(Task)
        case ambiguous([Task])
        case none
    }

    /// A descriptive request must match every significant word; no partial similarity score.
    public static func resolve(_ rawTarget: String, among tasks: [Task]) -> Resolution {
        guard !tasks.isEmpty else { return .none }

        let target = normalize(rawTarget)
        if target.isEmpty || genericTargets.contains(target) {
            return collapse(tasks)
        }
        if target == "all" || target.contains("all task") || target.contains("everything") {
            return .ambiguous(tasks)
        }
        let terms = tokens(in: target).filter { !ignoredTerms.contains($0) }
        if let ordinal = ordinal(in: terms), tasks.indices.contains(ordinal) {
            return .one(tasks[ordinal])
        }

        // In "the codex one", "one" is filler, not ordinal 0.
        let describing = terms.filter { $0 != "one" }
        guard !describing.isEmpty else { return collapse(tasks) }
        let hits = tasks.filter { task in
            let searchable = tokens(in: task.brief)
                + tokens(in: HarnessRoster.current.displayName(for: task.harness))
                + tokens(in: task.model ?? "")
                + tokens(in: task.reasoning.displayName)
            return describing.allSatisfy { term in
                searchable.contains { matches(term: term, token: $0) }
            }
        }
        return collapse(hits)
    }

    /// Prefix match at four or more characters: "finding" matches "Find", but "on" never matches "options".
    private static func matches(term: String, token: String) -> Bool {
        if term == token { return true }
        let shorter = term.count < token.count ? term : token
        guard shorter.count >= 4 else { return false }
        return term.hasPrefix(token) || token.hasPrefix(term)
    }

    private static func collapse(_ tasks: [Task]) -> Resolution {
        switch tasks.count {
        case 0: .none
        case 1: .one(tasks[0])
        default: .ambiguous(tasks)
        }
    }

    private static func normalize(_ value: String) -> String {
        value.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func tokens(in value: String) -> [String] {
        normalize(value).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    /// "one" is an ordinal only when it is the only term left.
    private static func ordinal(in terms: [String]) -> Int? {
        let unique = Set(terms)
        if unique.contains("first") || unique.contains("1") { return 0 }
        if unique.contains("second") || unique.contains("two") || unique.contains("2") { return 1 }
        if unique.contains("third") || unique.contains("three") || unique.contains("3") { return 2 }
        if terms == ["one"] { return 0 }
        return nil
    }

    private static let genericTargets: Set<String> = [
        "it", "that", "task", "the task", "background task", "the background task"
    ]

    private static let ignoredTerms: Set<String> = [
        "stop", "cancel", "background", "task", "tasks", "work", "doing",
        "the", "a", "an", "it", "that", "this", "please"
    ]
}
