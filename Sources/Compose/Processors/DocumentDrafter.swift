import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

// Runs after the staging minted the document and the voice spoke; the draft lands in the seeded body blocks when the call returns.

/// Writes a document kind's first draft from the conversation and the board.
public struct DocumentDrafter: DocumentDrafting {

    public typealias ModelCall = @Sendable (_ instructions: String, _ message: String) async throws -> String

    public static let defaultTimeout: TimeInterval = 12
    public static let historyTurns = 12
    /// An anchored block travels separately and is clipped less.
    static let messageCharacterLimit = 1_200
    static let anchoredCharacterLimit = 3_000
    static let boardCharacterLimit = 4_000

    public static let questionRule = "After the document, you may add one last line `Question: <one short question>` when one thing the person has not said would change it. Otherwise add nothing."

    /// The prefix of the trace line written when no draft is used.
    public static let noDraftPrefix = "document drafter wrote nothing: "

    private let call: ModelCall
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = DocumentDrafter.defaultTimeout, call: @escaping ModelCall) {
        self.call = call
        self.timeout = timeout
    }

    // MARK: - The call

    public func draft(kind: DocumentKind, input: DocumentDraftInput) async -> DocumentDraft? {
        // A brief document is the agent brief itself; no model writes it.
        if kind.id == DocumentKind.brief.id {
            let words = [input.heldRequest, input.utterance].compactMap { $0 }
            return Self.parse(TaskBrief(turn: TurnInput(words: words, op: input.op),
                                        board: input.brief ?? TaskBrief.Board()).text,
                              sections: kind.sections)
        }
        let instructions = kind.draft.instructions + "\n\n" + Self.questionRule
        let message = Self.message(for: Self.filtered(input, reads: kind.draft.reads))
        let call = self.call
        let timeout = self.timeout
        enum Attempt: Sendable {
            case text(String)
            case failed(String)
            case timedOut
        }
        let attempt: Attempt = await withTaskGroup(of: Attempt?.self) { group in
            group.addTask {
                do {
                    return .text(try await call(instructions, message))
                } catch {
                    return .failed(error.localizedDescription)
                }
            }
            group.addTask {
                try? await sleepWithoutStalling(seconds: timeout)
                return Task.isCancelled ? nil : .timedOut
            }
            var first: Attempt = .timedOut
            while let next = await group.next() {
                if let next { first = next; break }
            }
            group.cancelAll()
            return first
        }
        switch attempt {
        case .timedOut:
            Trace.line(Self.noDraftPrefix + "\(kind.id) timed out")
            return nil
        case let .failed(reason):
            Trace.line(Self.noDraftPrefix + "\(kind.id) error — \(reason)")
            return nil
        case let .text(raw):
            let draft = Self.parse(raw, sections: kind.sections)
            // A subheading is content; the kind's own section headings alone are not.
            let sectionHeadings = Set(kind.sections.map { "## \($0)" })
            guard draft.blocks.contains(where: { $0.kind != .heading || !sectionHeadings.contains($0.markdown) }) else {
                Trace.line(Self.noDraftPrefix + "\(kind.id) empty output")
                return nil
            }
            Trace.line("document drafter wrote \(kind.id) blocks=\(draft.blocks.count) question=\(draft.question != nil)")
            return draft
        }
    }

    // MARK: - The request

    public static func message(for input: DocumentDraftInput) -> String {
        var sections: [String] = [
            "Current request (defines the task): " + quoted(input.utterance),
            "The reference material below may include unrelated past work. Use only facts about this request's subject; do not expand its scope."
        ]
        // The notepad is what the person and assistant agreed: the brief's first input.
        if let notepad = trimmedOrNil(input.notepad) {
            sections.append("The board's notepad (what the person and the assistant agreed; its decisions and agreed wording are requirements for this task when they concern it):\n"
                + clip(notepad, Notepad.briefCharacterLimit))
        }
        let conversation = conversationForDraft(input.conversation)
        if !conversation.isEmpty {
            let lines = conversation.map { message in
                let who = message.role == .user ? "Person" : "Assistant"
                return "\(who): \(clip(message.text, messageCharacterLimit))"
            }
            sections.append("Conversation, oldest first:\n" + lines.joined(separator: "\n"))
        }
        if let anchored = trimmedOrNil(input.anchoredText) {
            sections.append("The part of the board the person pointed at:\n" + clip(anchored, anchoredCharacterLimit))
        }
        var board: [String] = []
        if let name = trimmedOrNil(input.boardName) {
            board.append(BoardNameContext.line(name, placeholder: input.boardNameIsPlaceholder))
        }
        if let cwd = trimmedOrNil(input.cwd) { board.append("Folder: \(cwd)") }
        if let logs = trimmedOrNil(input.appLogs) {
            board.append("Bicycle's own logs for this board: \(logs) (one JSON object per line, each with an ISO `ts` time)")
        }
        if let topic = trimmedOrNil(input.topic) { board.append("Topic of the conversation: \(topic)") }
        if !board.isEmpty { sections.append(board.joined(separator: "\n")) }
        if !input.filesInPlay.isEmpty {
            sections.append("Files the conversation is reading:\n"
                + input.filesInPlay.map { "- \($0)" }.joined(separator: "\n"))
        }
        if let memory = trimmedOrNil(input.workingMemory) {
            sections.append("Board notes:\n" + clip(memory, boardCharacterLimit))
        }
        if let inFlight = trimmedOrNil(input.inFlight) {
            sections.append("Background tasks already running:\n" + inFlight)
        }
        if let context = trimmedOrNil(input.assembledContext.map(BoardContextViews.withoutBoardLayout)) {
            sections.append("Additional reference material from the voice model (may include unrelated tasks):\n" + context)
        }
        if let held = trimmedOrNil(input.heldRequest) {
            sections.append("Earlier, the person asked for an agent without saying the task: \(quoted(held))")
            sections.append("Then the person said what it should do: \(quoted(input.utterance))")
        } else {
            sections.append("The person's request, the words that started this dispatch: \(quoted(input.utterance))")
        }
        return sections.joined(separator: "\n\n")
    }

    /// Canvas's own fixed lines are left out: the drafter would repeat them.
    public static func conversationForDraft(_ messages: [ConversationMessage]) -> [ConversationMessage] {
        Array(messages.filter { !isCanvasLine($0) }.suffix(historyTurns))
    }

    public static func isCanvasLine(_ message: ConversationMessage) -> Bool {
        if message.role == .context { return true }
        guard message.role == .assistant else { return false }
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return true }
        if canvasLinePrefixes.contains(where: { text.hasPrefix($0) }) { return true }
        return canvasFixedLines.contains(text)
    }

    /// Lines Canvas writes into the conversation under its own name.
    static let canvasLinePrefixes = [
        "[Canvas]", "[Task ",
        "Updated the work brief", "Could not update the work brief", "The work brief is already at version",
        "Sending this to ", "Moving that to ",
    ]

    /// Whole sentences Canvas speaks in the assistant's place.
    static let canvasFixedLines: Set<String> = CanvasLines.fixedLines

    /// `nil` when the message carries none.
    public static func anchoredText(in message: String) -> String? {
        for preface in [UserContextAggregator.anchoredPreface, UserContextAggregator.clickedIslandPreface,
                        UserContextAggregator.pastedPreface, UserContextAggregator.pastedImagePreface] {
            guard let range = message.range(of: "\n\n(" + preface + "\n") else { continue }
            var body = String(message[range.upperBound...])
            if body.hasSuffix("\n)") { body.removeLast(2) }
            return trimmedOrNil(body)
        }
        return nil
    }


    /// Keeps only the fields the kind reads. The utterance is always kept.
    public static func filtered(_ input: DocumentDraftInput,
                                reads: Set<DocumentKind.DraftRecipe.Reads>) -> DocumentDraftInput {
        var kept = DocumentDraftInput(utterance: input.utterance, heldRequest: input.heldRequest)
        if reads.contains(.conversation) { kept.conversation = input.conversation }
        if reads.contains(.workingMemory) { kept.workingMemory = input.workingMemory }
        if reads.contains(.anchored) { kept.anchoredText = input.anchoredText }
        if reads.contains(.inFlight) { kept.inFlight = input.inFlight }
        if reads.contains(.board) {
            kept.boardName = input.boardName
            kept.boardNameIsPlaceholder = input.boardNameIsPlaceholder
            kept.cwd = input.cwd
            kept.appLogs = input.appLogs
        }
        if reads.contains(.topic) { kept.topic = input.topic }
        if reads.contains(.filesInPlay) { kept.filesInPlay = input.filesInPlay }
        if reads.contains(.assembledContext) { kept.assembledContext = input.assembledContext }
        if reads.contains(.notepad) { kept.notepad = input.notepad }
        return kept
    }

    // MARK: - The output

    /// "Task: …" or "## Task" output → blocks in the kind's section order, plus the question. Leading text goes to the first section; empty sections are left out.
    public static func parse(_ output: String, sections: [String]) -> DocumentDraft {
        guard !sections.isEmpty else { return DocumentDraft(blocks: []) }
        var lines = output.components(separatedBy: "\n")
        // A last `Question:` line becomes the question.
        var question: String?
        while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeLast() }
        if let last = lines.last, let asked = rest(of: last, after: "Question") {
            question = asked.isEmpty ? nil : asked
            lines.removeLast()
        }
        var bodies: [Int: [String]] = [:]
        var current = 0
        for line in lines {
            if let start = sectionStart(line, sections: sections) {
                current = start.index
                if !start.text.isEmpty { bodies[current, default: []].append(start.text) }
                continue
            }
            bodies[current, default: []].append(line)
        }
        var blocks: [EditableBlock] = []
        for (index, section) in sections.enumerated() {
            let body = (bodies[index] ?? []).joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }
            blocks.append(EditableBlock(id: EditableBlock.newID(), kind: .heading, markdown: "## \(section)"))
            blocks.append(contentsOf: EditableBlock.split(body, keeping: EditableBlock.newID()))
        }
        return DocumentDraft(blocks: blocks, question: question)
    }

    static func sectionStart(_ line: String, sections: [String]) -> (index: Int, text: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let heading = trimmed.hasPrefix("#")
        let text = heading ? trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces) : trimmed
        // The longest name first, so "Done when" is not read as a shorter name.
        let ordered = sections.enumerated().sorted { $0.element.count > $1.element.count }
        for (index, section) in ordered {
            if heading {
                var name = text
                if name.hasSuffix(":") { name.removeLast() }
                if name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(section) == .orderedSame {
                    return (index, "")
                }
            } else if let after = rest(of: text, after: section) {
                return (index, after)
            }
        }
        return nil
    }

    static func rest(of line: String, after name: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let prefix = name + ":"
        guard trimmed.count >= prefix.count,
              trimmed.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else { return nil }
        return trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
    }

    // MARK: - Onto the seeded document

    /// Each section's first drafted block takes the seeded empty block's id (`split(keeping:)`); the rest get new ids.
    public static func amendments(for draft: DocumentDraft, onto seeded: EditableDocument,
                                  surface: SurfaceID = "") -> [(Address, [EditableBlock])] {
        draft.amendments(onto: seeded, surface: surface)
    }

    // MARK: - Helpers

    private static func quoted(_ text: String) -> String {
        "\u{201C}" + text.trimmingCharacters(in: .whitespacesAndNewlines) + "\u{201D}"
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + "…" : trimmed
    }

    private static func trimmedOrNil(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}
