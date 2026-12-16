import Base
import Foundation

public struct BoardContextAuthorView: Sendable, Equatable {
    public var topic: String?
    public var recentTurns: [ConversationMessage]
    public var facts: [BoardContext.Fact]
    public var finishedAnswers: [BoardContext.Work.Answer]

    public init(topic: String?, recentTurns: [ConversationMessage], facts: [BoardContext.Fact],
                finishedAnswers: [BoardContext.Work.Answer]) {
        self.topic = topic
        self.recentTurns = recentTurns
        self.facts = facts
        self.finishedAnswers = finishedAnswers
    }
}

public struct BoardContextCollaborationView: Sendable, Equatable {
    public var topic: String?
    public var objects: [BoardContext.Board.Object]
    public var changes: [ChangeLog.Event]
    public var facts: [BoardContext.Fact]

    public init(topic: String?, objects: [BoardContext.Board.Object], changes: [ChangeLog.Event],
                facts: [BoardContext.Fact]) {
        self.topic = topic
        self.objects = objects
        self.changes = changes
        self.facts = facts
    }
}

/// Pure renderings; each model reads one, so none assembles its own picture of the board.
public enum BoardContextViews {

    public static let authorTurnCount = 6
    /// Characters.
    public static let voiceExcerptCharacters = 200

    // MARK: - Voice

    /// Empty when the record holds nothing.
    public static func voicePromptSection(_ record: BoardContext) -> String {
        var blocks: [String] = []
        if let selected = record.facts.previewSelection { blocks.append(selected.context) }
        if let layout = record.facts.projectLayout { blocks.append(layout.text) }

        if !record.board.objects.isEmpty {
            let lines = record.board.objects.map(voiceLine(for:))
            blocks.append(boardPreface + lines.joined(separator: "\n"))
            blocks += documentSections(record.board.objects)
        }
        if !record.changes.events.isEmpty {
            let lines = record.changes.events.map(ChangeLog.sentence(for:))
            blocks.append(changesPreface + lines.joined(separator: "\n"))
        }
        if !record.facts.filesInPlay.isEmpty {
            let lines = record.facts.filesInPlay.map { "- \($0.title) (\($0.source))" }
            blocks.append("Files in play:\n" + lines.joined(separator: "\n"))
        }
        if !record.facts.recallPassages.isEmpty {
            let lines = record.facts.recallPassages.map { "- \($0.title) (\($0.source)): \(excerpt($0.text))" }
            blocks.append("Recalled from this board:\n" + lines.joined(separator: "\n"))
        }
        if !record.facts.pastes.isEmpty {
            blocks.append("The user pasted:\n" + pasteLines(record.facts.pastes).joined(separator: "\n"))
        }
        if let offer = record.conversation.heldOffer, !offer.isEmpty {
            blocks.append("Offer waiting for an answer: \(offer)")
        }
        if !record.work.inFlight.isEmpty || !record.work.finishedAnswers.isEmpty {
            var lines = record.work.inFlight.map { task in
                "- \(task.kind == .lookup ? "look-up" : "work sent"), \(task.state.rawValue): \(task.brief)"
            }
            lines += record.work.finishedAnswers.map { "- answered: \($0.brief) — \($0.spoken)" }
            blocks.append(workPreface + lines.joined(separator: "\n"))
        }
        return blocks.joined(separator: "\n\n")
    }

    /// Characters per paste; same sizes as documents so the context budget does not grow.
    public static let voicePasteCharacters = voiceDocumentCharacters
    public static let voicePasteBudget = voiceDocumentBudget

    /// Newest last. An image's line is kept whole; others are clipped while the budget lasts, then cut to the short excerpt.
    static func pasteLines(_ pastes: [BoardContext.Fact]) -> [String] {
        var budget = voicePasteBudget
        return pastes.map { fact in
            let text: String
            if fact.title == BoardContextBuilder.pastedImageTitle {
                text = fact.text
            } else if budget >= minimumDocumentCharacters {
                text = clipped(fact.text, to: min(voicePasteCharacters, budget))
                budget -= text.count
            } else {
                text = excerpt(fact.text)
            }
            return "- \(fact.title) (\(fact.source)): \(text)"
        }
    }

    /// Characters.
    public static let voiceDocumentCharacters = 3000
    /// Characters.
    public static let voiceDocumentBudget = 6000
    /// Below this remaining budget, a document gets its title line only.
    static let minimumDocumentCharacters = 200

    /// Edit target first, then on-screen, then minimized documents (title only).
    static func documentSections(_ objects: [BoardContext.Board.Object]) -> [String] {
        let documents = objects.compactMap { object in object.document.map { (id: object.id, document: $0) } }
        func rank(_ document: BoardContext.Board.DocumentText) -> Int {
            document.isEditTarget ? 0 : document.onScreen ? 1 : 2
        }
        let ordered = documents.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element.document), rank(b.element.document))
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
        var budget = voiceDocumentBudget
        return ordered.map { id, document in
            let head = "Document \"\(document.title)\" (\(document.kindName)), island \(id), version \(document.version)"
            guard document.onScreen, budget >= minimumDocumentCharacters else { return head + " (text not shown)" }
            let body = clipped(document.markdown, to: min(voiceDocumentCharacters, budget))
            budget -= body.count
            return head + ":\n" + body
        }
    }

    /// `limit` includes the "… (clipped, N characters total)" marker.
    static func clipped(_ markdown: String, to limit: Int) -> String {
        guard markdown.count > limit else { return markdown }
        let marker = "… (clipped, \(markdown.count) characters total)"
        return String(markdown.prefix(max(0, limit - marker.count))) + marker
    }

    /// The brief composer reads this so a brief's Context never describes the board.
    public static func withoutBoardLayout(_ text: String) -> String {
        let heads = [boardPreface, changesPreface].map { String($0.prefix { $0 != "\n" }) }
        var skipping = false
        var kept: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if heads.contains(where: { line.hasPrefix($0) }) { skipping = true; continue }
            // A list runs to the next blank line.
            if skipping, line.trimmingCharacters(in: .whitespaces).isEmpty { skipping = false }
            if !skipping { kept.append(line) }
        }
        return kept.joined(separator: "\n")
    }

    static let boardPreface = "On the board now — refer to these by id; who made each one is in brackets:\n"
    static let changesPreface = "What changed on the board since this topic started, oldest first — "
        + "if it changes the picture, say so in one sentence:\n"
    static let workPreface = "In flight right now — answer from this if asked what is running or what "
        + "came back; do not start another one for the same question:\n"

    static func voiceLine(for object: BoardContext.Board.Object) -> String {
        let name = object.label.map { "\($0) (\(object.id))" } ?? object.id
        var line = "- \(name), \(object.kind) [\(authorPhrase(object.author))]"
        if object.lastEditedBy != object.author {
            line += " last edited by \(authorPhrase(object.lastEditedBy))"
        }
        if object.kind != "edge" {
            let outgoing = object.connections.filter { $0.direction == .outgoing }
            if !outgoing.isEmpty {
                let targets = outgoing.map { connection -> String in
                    let target = connection.label ?? connection.objectID
                    return connection.edgeLabel.map { "\(target) if \($0)" } ?? target
                }
                line += "; leads to " + targets.joined(separator: ", ")
            }
        }
        return line
    }

    static func authorPhrase(_ author: BoardContext.Author) -> String {
        switch author {
        case .user: "the user"
        case .collaboration: "the sketch model"
        case .author: "the island author"
        case .voiceLegacy: "the voice model"
        }
    }

    static func excerpt(_ text: String) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard flat.count > voiceExcerptCharacters else { return flat }
        return String(flat.prefix(voiceExcerptCharacters)) + "…"
    }

    // MARK: - Jev

    /// Facts carry title and source only; Jev decides from presence, not content.
    public static func jevState(_ record: BoardContext) -> [String: Any] {
        var state: [String: Any] = [
            "builtAt": record.builtAt.formatted(.iso8601),
            "turnCount": record.conversation.turns.count,
            "board": record.board.objects.map { object -> [String: Any] in
                var entry: [String: Any] = [
                    "id": object.id,
                    "kind": object.kind,
                    "author": object.author.rawValue,
                    "lastEditedBy": object.lastEditedBy.rawValue,
                    "connections": object.connections.map { connection -> [String: Any] in
                        var link: [String: Any] = ["objectID": connection.objectID,
                                                   "direction": connection.direction.rawValue]
                        if let label = connection.edgeLabel { link["edgeLabel"] = label }
                        return link
                    },
                ]
                if let label = object.label { entry["label"] = label }
                return entry
            },
            "changes": record.changes.events.map(ChangeLog.jevObject(for:)),
            "facts": [
                "filesInPlay": record.facts.filesInPlay.map(jevFact),
                "recallPassages": record.facts.recallPassages.map(jevFact),
                "pastes": record.facts.pastes.map(jevPaste),
            ],
            "work": [
                "inFlight": record.work.inFlight.map { task -> [String: Any] in
                    ["id": task.id, "kind": task.kind.rawValue, "state": task.state.rawValue, "brief": task.brief]
                },
                "finishedAnswers": record.work.finishedAnswers.map { answer -> [String: Any] in
                    ["id": answer.id, "brief": answer.brief]
                },
            ],
        ]
        if let selected = record.facts.previewSelection { state["previewSelection"] = selected.context }
        if let layout = record.facts.projectLayout {
            state["projectLayout"] = ["root": layout.source, "listing": layout.text]
        }
        if let topic = record.conversation.topic { state["topic"] = topic }
        if let offer = record.conversation.heldOffer { state["heldOffer"] = offer }
        return state
    }

    static func jevFact(_ fact: BoardContext.Fact) -> [String: Any] {
        ["title": fact.title, "source": fact.source]
    }

    /// The content reaches Jev through the context it shares with the voice model.
    static func jevPaste(_ fact: BoardContext.Fact) -> [String: Any] {
        var entry = jevFact(fact)
        guard fact.title == BoardContextBuilder.pastedLinkTitle else { return entry }
        if fact.text.hasPrefix("Content (read from") {
            entry["content"] = "read"
        } else if let line = fact.text.split(separator: "\n").first {
            entry["content"] = String(line.dropFirst("Content: ".count))
        }
        return entry
    }

    // MARK: - Author and collaboration

    public static func authorView(_ record: BoardContext) -> BoardContextAuthorView {
        BoardContextAuthorView(
            topic: record.conversation.topic,
            recentTurns: Array(record.conversation.turns.suffix(authorTurnCount)),
            facts: record.facts.filesInPlay + record.facts.recallPassages + record.facts.pastes,
            finishedAnswers: record.work.finishedAnswers)
    }

    public static func collaborationView(_ record: BoardContext) -> BoardContextCollaborationView {
        BoardContextCollaborationView(
            topic: record.conversation.topic,
            objects: record.board.objects.filter { $0.kind != "island" },
            changes: record.changes.events,
            facts: record.facts.filesInPlay + record.facts.recallPassages + record.facts.pastes)
    }
}
