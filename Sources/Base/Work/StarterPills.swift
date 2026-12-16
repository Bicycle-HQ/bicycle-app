import Foundation

/// One suggestion on an empty board: the pill's text and the sentence pressing it says.
public struct StarterPill: Hashable, Sendable {
    public let label: String
    public let words: String

    public init(label: String, words: String) {
        self.label = label
        self.words = words
    }
}

/// Picks three starter pills for a new board: one to understand, one to do, one to explore.
public enum StarterPills {

    /// What a quick local look at the board's folder found.
    public struct Facts: Sendable, Equatable {
        /// The repository or folder name; nil when the board has no folder.
        public var name: String?
        public var isEmpty = false
        public var mostlyDocuments = false
        public var hasTests = false
        public var uncommitted = false
        /// Set when the current branch is ahead of its upstream.
        public var aheadBranch: String?
        public var pullRequest: Int?
        public var newToUser = false
        public var othersCommittedThisWeek = false

        public init(name: String? = nil) { self.name = name }
    }

    enum Kind: CaseIterable { case understand, doIt, explore }

    /// Exactly three pills, in understand, do, explore order.
    public static func pick(_ facts: Facts) -> [StarterPill] {
        let found = facts.name.map { candidates(facts, name: $0) } ?? []
        return Kind.allCases.map { kind in found.first { $0.kind == kind }?.pill ?? fallback(kind) }
    }

    /// Folder candidates, best first within each kind.
    static func candidates(_ f: Facts, name: String) -> [(kind: Kind, pill: StarterPill)] {
        var out: [(kind: Kind, pill: StarterPill)] = []
        if let pr = f.pullRequest {
            out.append((.doIt, StarterPill(label: "Review PR #\(pr)", words: "Review pull request #\(pr)")))
        }
        if f.uncommitted {
            out.append((.doIt, StarterPill(label: "Review my changes", words: "Review my uncommitted changes in \(name)")))
        }
        if f.uncommitted || f.aheadBranch != nil {
            let target = f.aheadBranch.map { "the \($0) branch" } ?? "my changes in \(name)"
            out.append((.doIt, StarterPill(label: "Raise a PR", words: "Raise a pull request for \(target)")))
        }
        if f.isEmpty {
            out.append((.doIt, StarterPill(label: "Help me plan a new project",
                                           words: "Help me plan a new project in \(name)")))
        }
        if f.newToUser {
            out.append((.understand, StarterPill(label: "Walk me through \(name)",
                                                 words: "Walk me through the \(name) codebase")))
        }
        if f.mostlyDocuments {
            out.append((.understand, StarterPill(label: "Summarize these documents",
                                                 words: "Summarize the documents in \(name)")))
        }
        if f.othersCommittedThisWeek {
            out.append((.explore, StarterPill(label: "What changed this week?",
                                              words: "What changed in \(name) this week?")))
        }
        if f.hasTests {
            out.append((.explore, StarterPill(label: "How is \(name) tested?", words: "How is \(name) tested?")))
        }
        return out
    }

    /// What Bicycle can do anywhere, for a kind the folder gave nothing for.
    static func fallback(_ kind: Kind) -> StarterPill {
        switch kind {
        case .understand: StarterPill(label: "Explain an idea on the whiteboard",
                                      words: "Explain an idea to me on the whiteboard")
        case .doIt: StarterPill(label: "Help me decide", words: "Help me make a decision")
        case .explore: StarterPill(label: "Brainstorm with me", words: "Brainstorm with me")
        }
    }
}
