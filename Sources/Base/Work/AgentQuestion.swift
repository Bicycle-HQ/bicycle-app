import Foundation

/// A question a background agent asked the person mid-run, journaled when asked and answered.
public struct AgentQuestion: Codable, Sendable, Equatable, Identifiable {
    public struct Option: Codable, Sendable, Equatable {
        public let label: String
        public let description: String?

        public init(label: String, description: String? = nil) {
            self.label = label
            self.description = description
        }
    }

    public struct Item: Codable, Sendable, Equatable {
        public let question: String
        public let header: String
        /// Empty for an open question; the person types or says the answer.
        public let options: [Option]
        public let multiSelect: Bool

        public init(question: String, header: String = "", options: [Option] = [], multiSelect: Bool = false) {
            self.question = question
            self.header = header
            self.options = options
            self.multiSelect = multiSelect
        }
    }

    /// The CLI's request id while the run waits; the journal's key after.
    public let id: String
    public let runID: UUID
    /// The island the run works on; the question is shown there.
    public let islandID: String?
    public let items: [Item]
    /// Question text → answer, filled as the person answers each item.
    public var answers: [String: String]
    public let askedAt: Date

    public init(id: String, runID: UUID, islandID: String?, items: [Item],
                answers: [String: String] = [:], askedAt: Date = Date()) {
        self.id = id
        self.runID = runID
        self.islandID = islandID
        self.items = items
        self.answers = answers
        self.askedAt = askedAt
    }

    /// The tool the CLI asks the person through.
    public static let toolName = "AskUserQuestion"

    /// The first item still waiting for an answer.
    public var nextItem: Item? { items.first { answers[$0.question] == nil } }
    public var isAnswered: Bool { nextItem == nil }

    /// The id of one item's island piece.
    public func pieceID(_ item: Item) -> String {
        "\(id)#\(items.firstIndex(of: item) ?? 0)"
    }

    /// The item a piece id names.
    public func item(forPiece pieceID: String) -> Item? {
        guard pieceID.hasPrefix(id + "#"), let index = Int(pieceID.dropFirst(id.count + 1)),
              items.indices.contains(index) else { return nil }
        return items[index]
    }

    /// One line per item, for the voice and the notification.
    public var spoken: String {
        items.map { item in
            let options = item.options.map(\.label)
            return options.isEmpty ? item.question
                : "\(item.question) (\(options.joined(separator: ", ")))"
        }.joined(separator: " ")
    }

    /// The next open item, held so a spoken or typed reply can answer it.
    public var offer: Decide.Offer? {
        guard let item = nextItem else { return nil }
        let options = item.options.enumerated().map { JevAnswers.Option(key: "option_\($0.offset + 1)", label: $0.element.label) }
        return Decide.Offer(asked: item.question,
                            kind: .agentQuestion(.init(questionID: id, item: item.question, options: options)))
    }

    /// What the agent reads when the answer comes after its run ended.
    public var answerMessage: String {
        "You asked the person a question and the run ended before they answered. They have answered now:\n"
            + items.map { "- \($0.question) → \(answers[$0.question] ?? "(no answer)")" }.joined(separator: "\n")
            + "\nCarry on with the task using these answers."
    }
}
