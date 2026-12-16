import Foundation

// Every background agent's brief is this text, in this order:
// the person's exact words, Bicycle's reading of them, the board's name, the island in question, the board
// conversation, the skill's sections, and last the skill's one job line.

public struct TaskBrief: Sendable, Equatable {

    public struct Turn: Sendable, Equatable {
        public enum Speaker: String, Sendable { case person = "Person", bicycle = "Bicycle", agent = "Agent" }
        public var speaker: Speaker
        public var text: String

        public init(_ speaker: Speaker, _ text: String) {
            self.speaker = speaker
            self.text = text
        }
    }

    /// The island the work is about, with everything it shows.
    public struct Island: Sendable, Equatable {
        public var id: String
        public var label: String
        public var content: String

        public init(id: String, label: String, content: String) {
            self.id = id
            self.label = label
            self.content = content
        }

        var body: String {
            let name: String = label.isEmpty ? id : id + " \u{2014} " + label
            let shown: String = TaskBrief.trimmed(content)
            return shown.isEmpty ? name : name + "\n\n" + shown
        }

        /// The one reading of an island for a brief: whatever the island shows, in full.
        public init?(_ object: CanvasObject?) {
            guard let object, let island = object.island else { return nil }
            let shown: [String?] = [island.editable?.markdown, island.document?.text, island.pastedText,
                         island.preview.map { $0.title + " " + $0.url.absoluteString }, island.webURL?.absoluteString]
            self.init(id: object.id, label: object.label ?? island.editable?.title ?? "",
                      content: shown.compactMap { $0 }.first { !TaskBrief.trimmed($0).isEmpty } ?? "")
        }
    }

    /// What the board holds besides the dispatching turn.
    public struct Board: Sendable, Equatable {
        public var name: String?
        public var conversation: [Turn]
        public var island: Island?
        public var views: [String]

        public init(name: String? = nil, conversation: [Turn] = [], island: Island? = nil, views: [String] = []) {
            self.name = name
            self.conversation = conversation
            self.island = island
            self.views = views
        }

        /// The board conversation comes from its ledger, the one record every send path reads: the last
        /// `conversationLimit` turns, or every turn since `since` (a card opening) when those are more.
        public init(ledger: (any ConversationLedger)?, scope: ConversationScope?, since: Date? = nil,
                    name: String? = nil, island: Island? = nil, views: [String] = []) {
            let recent = scope.flatMap { try? ledger?.recentTurns($0, count: TaskBrief.conversationLimit) } ?? []
            let card = scope.flatMap { scope in since.flatMap { try? ledger?.turns(scope, since: $0) } } ?? []
            self.init(name: name, conversation: TaskBrief.turns(card.count > recent.count ? card : recent),
                      island: island, views: views)
        }

        /// The person's words a loop card's form took are answers, not talk.
        public mutating func leaveOutFormInput<P: LoopPack>(_ pack: P) {
            conversation.removeAll { $0.speaker == .person && pack.formTook($0.text) }
        }
    }

    public static let boardHeading = "Board"
    public static let wordsHeading = "The person's words"
    public static let readingHeading = "Bicycle's reading of the words"
    public static let jobHeading = "Job"
    public static let answersHeading = "Answers on the card"
    public static let openHeading = "Open \u{2014} decide and say what you chose"
    public static let islandHeading = "The island"
    public static let conversationHeading = "The conversation before"
    public static let imagesHeading = "Images"
    public static let pastedHeading = "Pasted"
    public static let viewsHeading = "Open views"
    public static let howToHeading = "How to do this job"
    public static let methodHeading = "How to answer"
    public static let doneHeading = "Saying it is done"
    public static let headings = [wordsHeading, readingHeading, boardHeading, islandHeading, conversationHeading,
                                  answersHeading, openHeading, imagesHeading, pastedHeading, viewsHeading, howToHeading,
                                  jobHeading]

    /// The most recent board turns a brief carries, unless a card's talk since it opened is longer.
    public static let conversationLimit = 40

    public var boardName: String?
    /// Word for word, from the turns; never a said-back paraphrase.
    public var words: [String]
    /// Bicycle's said-back paraphrase; nil when it adds nothing to the words.
    public var reading: String?
    /// What the skill that sent this asks for, in one line; nil for the person's own request.
    public var job: String?
    /// The skill's own section for its job (`PresentationSkill.Presentation.job`); just before the job line.
    public var howTo: String?
    /// One line per question the person settled, or a fact found, on a loop card.
    public var answers: [String]
    /// Questions the person left open, with Bicycle's suggestion; the agent decides and says what it chose.
    public var open: [String]
    public var island: Island?
    public var conversation: [Turn]
    /// What came with the words on the turn; each renders its own lines.
    public var attachments: [TurnAttachment]
    public var views: [String]

    /// The one way to build a brief. A person's turn that repeats one of the words is left out of `conversation`.
    public init(turn: TurnInput, reading: String? = nil, job: String? = nil, howTo: String? = nil,
                answers: [String] = [], open: [String] = [], board: Board) {
        var said: [String] = []
        for word in turn.words.map(Self.spoken) where !word.isEmpty && said.last != word { said.append(word) }
        boardName = board.name.map(Self.trimmed).flatMap { $0.isEmpty ? nil : $0 }
        words = said
        self.reading = reading.map(Self.trimmed).flatMap { $0.isEmpty || said.contains($0) ? nil : $0 }
        self.job = job.map(Self.trimmed).flatMap { $0.isEmpty ? nil : $0 }
        self.howTo = howTo.map(Self.trimmed).flatMap { $0.isEmpty ? nil : $0 }
        self.answers = answers
        self.open = open
        island = board.island
        conversation = board.conversation.filter { !$0.text.isEmpty && !($0.speaker == .person && said.contains($0.text)) }
        attachments = turn.attachments.reduce(into: [TurnAttachment]()) { if !$0.contains($1) { $0.append($1) } }
        views = Self.unique(board.views)
    }

    /// A person's turn loses the context Bicycle appended to it. Context rows are what agents said: task results
    /// and the person's own session the board was made from.
    public static func turns(_ messages: [ConversationMessage]) -> [Turn] {
        messages.map { message in
            switch message.role {
            case .user: Turn(.person, TurnAttachment.pastedImage(inTurn: message.text)
                .map { $0.briefLines.map { $0.line }.joined(separator: " ") } ?? spoken(message.text))
            case .assistant: Turn(.bicycle, trimmed(message.text))
            case .context: Turn(.agent, trimmed(message.text))
            }
        }
    }

    public var sections: [(heading: String, body: String)] {
        var bodies: [String: String] = [
            Self.wordsHeading: words.map { "\u{201C}" + $0 + "\u{201D}" }.joined(separator: "\n\n"),
            Self.readingHeading: reading ?? "",
            Self.boardHeading: boardName ?? "",
            Self.islandHeading: island?.body ?? "",
            Self.conversationHeading: Self.talk(conversation),
            Self.answersHeading: answers.map { "- " + $0 }.joined(separator: "\n"),
            Self.openHeading: open.map { "- " + $0 }.joined(separator: "\n"),
            Self.viewsHeading: views.map { "- " + $0 }.joined(separator: "\n"),
            Self.howToHeading: howTo ?? "",
            Self.jobHeading: job ?? "",
        ]
        for (heading, line) in attachments.flatMap(\.briefLines) {
            bodies[heading] = bodies[heading].map { $0 + "\n\n" + line } ?? line
        }
        let order = Self.headings + bodies.keys.filter { !Self.headings.contains($0) }.sorted()
        return Self.ordered(order.compactMap { heading in
            bodies[heading].flatMap { $0.isEmpty ? nil : (heading: heading, body: Self.nested($0)) }
        })
    }

    /// A `## ` heading inside a section's text (a design doc in a view) would end the section; it goes one level down.
    static func nested(_ body: String) -> String {
        body.components(separatedBy: "\n").map { $0.hasPrefix("## ") ? "#" + $0 : $0 }.joined(separator: "\n")
    }

    public var text: String { BrainstormDoc.markdown(sections) }

    /// A brief as it stands with its conversation taken again from `board`, so talk after the doc was written goes
    /// too, and what came with the sending turn added.
    public static func retakingConversation(_ brief: String, from board: Board,
                                            attachments: [TurnAttachment] = []) -> String {
        let kept = BrainstormDoc.parse(brief).filter { $0.heading != conversationHeading }
        let words = (kept.first { $0.heading == wordsHeading }?.body ?? "").components(separatedBy: "\n\n")
            .map { trimmed($0).trimmingCharacters(in: CharacterSet(charactersIn: "\u{201C}\u{201D}")) }
        let added = Set(attachments.flatMap(\.briefLines).map { $0.heading }).subtracting(kept.map { $0.heading })
        let fresh = TaskBrief(turn: TurnInput(words: words, attachments: attachments), board: board).sections
            .filter { $0.heading == conversationHeading || added.contains($0.heading) }
        guard !fresh.isEmpty else { return BrainstormDoc.markdown(kept) }
        return BrainstormDoc.markdown(ordered(kept + fresh))
    }

    static func talk(_ turns: [Turn]) -> String {
        turns.map { $0.speaker.rawValue + ": " + $0.text }.joined(separator: "\n\n")
    }

    /// The run's own sections, added at launch once its skill is picked: the skill's method and the done line.
    /// They go before the job line, which stays last.
    public static func withRunSections(_ brief: String, method: String?, done: String?) -> String {
        let added = [(methodHeading, method), (doneHeading, done)].compactMap { heading, body in
            body.map(trimmed).flatMap { $0.isEmpty ? nil : (heading: heading, body: $0) }
        }
        guard !added.isEmpty else { return brief }
        let text = BrainstormDoc.markdown(added)
        guard let job = brief.range(of: "\n\n## " + jobHeading + "\n", options: .backwards) else {
            return brief + "\n\n" + text
        }
        return String(brief[..<job.lowerBound]) + "\n\n" + text + String(brief[job.lowerBound...])
    }

    /// In the brief's order. A heading the brief does not know (a person's own section) goes before the job line.
    public static func ordered(_ sections: [(heading: String, body: String)]) -> [(heading: String, body: String)] {
        let beforeJob = Double(headings.count) - 1.5
        let rank = { (heading: String) -> Double in headings.firstIndex(of: heading).map(Double.init) ?? beforeJob }
        return sections.enumerated().sorted { first, second in
            let (a, b) = (rank(first.element.heading), rank(second.element.heading))
            return a != b ? a < b : first.offset < second.offset
        }.map(\.element)
    }

    static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The person's text without the context block Bicycle appends after it.
    static func spoken(_ text: String) -> String { trimmed(text.components(separatedBy: "\n\n(").first ?? text) }

    static func unique(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        return items.map(trimmed).filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
