import Foundation

// A `document` island's content: ordered Markdown blocks. Block ids are never renamed, so addresses survive relaunch.

public struct EditableBlock: Codable, Equatable, Sendable {
    /// Raw values are the page's wire contract (`web/document-island/src/blocks.js`).
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case heading, paragraph, list, table, image
    }

    public var id: String
    public var kind: Kind
    /// Has no blank line.
    public var markdown: String

    public init(id: String, kind: Kind, markdown: String) {
        self.id = id
        self.kind = kind
        self.markdown = markdown
    }

    /// "b-" plus 8 lowercase base-36 characters, as the page mints them.
    public static func newID() -> String {
        let digits = Array("0123456789abcdefghijklmnopqrstuvwxyz")
        return "b-" + String((0..<8).map { _ in digits[Int.random(in: 0..<digits.count)] })
    }

    /// Same rules as `kindOfMarkdown` in blocks.js.
    public static func kind(of markdown: String) -> Kind {
        let trimmed = markdown.drop { $0.isWhitespace }
        let first = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        if first.contains(/^#{1,6}\s/) { return .heading }
        if first.contains(/^(\s*[-*+]\s|\s*\d+\.\s)/) { return .list }
        if first.contains(/^\|.*\|\s*$/) { return .table }
        if first.contains(/^!\[[^\]]*\]\([^)]+\)\s*$/) { return .image }
        return .paragraph
    }

    /// The first block keeps `id`. Empty output gives one empty paragraph with `id`.
    public static func split(_ markdown: String, keeping id: String) -> [EditableBlock] {
        let parts = nodes(in: markdown)
        guard !parts.isEmpty else { return [EditableBlock(id: id, kind: .paragraph, markdown: "")] }
        return parts.enumerated().map { index, part in
            EditableBlock(id: index == 0 ? id : newID(), kind: kind(of: part), markdown: part)
        }
    }

    /// The page loads a block only when it is one node (`$nodeFromBlockMarkdown`). A blank line or a kind change ends
    /// a node; consecutive list/table/quote or paragraph lines join; a fenced code block is one node.
    public static func nodes(in markdown: String) -> [String] {
        var nodes: [String] = []
        var current: [String] = []
        var currentKind: LineKind?
        var inFence = false
        func close() {
            let text = current.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { nodes.append(text) }
            current = []
            currentKind = nil
        }
        for line in markdown.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inFence {
                current.append(line)
                if trimmed.hasPrefix("```") { inFence = false; close() }
                continue
            }
            if trimmed.isEmpty { close(); continue }
            let kind = LineKind(line, after: currentKind)
            if kind == .fence {
                close()
                current = [line]
                currentKind = .fence
                inFence = true
                continue
            }
            if kind != currentKind || kind == .single { close() }
            current.append(line)
            currentKind = kind
        }
        close()
        return nodes
    }

    private enum LineKind {
        case single, list, table, quote, paragraph, fence

        init(_ line: String, after previous: LineKind?) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { self = .fence; return }
            switch EditableBlock.kind(of: line) {
            case .heading, .image: self = .single
            case .list: self = .list
            case .table: self = .table
            case .paragraph:
                if trimmed.hasPrefix(">") { self = .quote }
                else if previous == .list, line.first?.isWhitespace == true { self = .list }
                else { self = .paragraph }
            }
        }
    }

    /// Splits multi-node blocks; the first part keeps the id, the rest get new ones.
    public static func oneNodeEach(_ blocks: [EditableBlock]) -> [EditableBlock] {
        blocks.flatMap { block -> [EditableBlock] in
            let parts = nodes(in: block.markdown)
            guard parts.count > 1 else { return [block] }
            return split(block.markdown, keeping: block.id)
        }
    }
}

public struct SentRecord: Codable, Equatable, Sendable {
    public var version: Int
    public var markdown: String
    public var taskID: UUID
    public var runID: UUID?

    public init(version: Int, markdown: String, taskID: UUID, runID: UUID? = nil) {
        self.version = version
        self.markdown = markdown
        self.taskID = taskID
        self.runID = runID
    }
}

/// Dispatch context retained with an unsent brief across app launches.
public struct EditableBriefOrigin: Codable, Equatable, Sendable {
    public var kind: DispatchKind
    public var route: BackgroundRoutePreference?
    public var parent: String?
    public var subject: String?
    public var subjectBlock: String?
    public var request: UUID?
    /// The board task the request's turn was routed to; the brief's run joins it.
    public var boardTask: UUID?
    /// Nil reads as no.
    public var notepadOutput: Bool?
    /// Nil reads as one.
    public var iterations: Int?
    public init(kind: DispatchKind, route: BackgroundRoutePreference?,
                parent: String?, subject: String?, subjectBlock: String?, request: UUID? = nil,
                boardTask: UUID? = nil, notepadOutput: Bool? = nil, iterations: Int? = nil) {
        self.kind = kind; self.route = route
        self.parent = parent; self.subject = subject; self.subjectBlock = subjectBlock
        self.request = request
        self.boardTask = boardTask
        self.notepadOutput = notepadOutput
        self.iterations = iterations
    }
}

public struct EditableDocument: Codable, Equatable, Sendable {
    public var kindID: DocumentKind.ID
    public var title: String
    public var blocks: [EditableBlock]
    /// Swift owns the version; each save is one.
    public var version: Int
    public var markedBlockIDs: [String]
    public var lastEditedBlockID: String?
    public var lastPatch: Patch?
    public var sent: SentRecord?
    public var dispatchOrigin: EditableBriefOrigin?

    public init(kindID: DocumentKind.ID, title: String, blocks: [EditableBlock], version: Int = 1) {
        self.kindID = kindID
        self.title = title
        self.blocks = blocks
        self.version = version
        self.markedBlockIDs = []
        self.lastEditedBlockID = nil
        self.lastPatch = nil
        self.sent = nil
    }

    /// Blocks joined by one blank line.
    public var markdown: String {
        blocks.map(\.markdown).joined(separator: "\n\n")
    }

    public func block(_ id: String) -> EditableBlock? {
        blocks.first { $0.id == id }
    }

    static let partLabelWordLimit = 8

    /// Body blocks labelled "<nearest heading>: <first words>" for `which_part`; just the words with no heading above.
    public var partOptions: [JevAnswers.Option] {
        var section: String?
        var options: [JevAnswers.Option] = []
        for block in blocks {
            if block.kind == .heading {
                section = Self.headingText(block.markdown)
                continue
            }
            // An image's Markdown is a path, so it is named "image".
            let text = block.kind == .image ? "image" : Self.firstWords(block.markdown)
            options.append(JevAnswers.Option(key: block.id, label: section.map { "\($0): \(text)" } ?? text))
        }
        return options
    }

    public var changedSinceSent: Bool {
        sent.map { markdown.trimmingCharacters(in: .whitespacesAndNewlines) != $0.markdown.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false
    }

    /// One heading and one empty paragraph per section.
    public static func seeded(kind: DocumentKind, title: String) -> EditableDocument {
        let blocks = kind.sections.flatMap { section in
            [EditableBlock(id: EditableBlock.newID(), kind: .heading, markdown: "## \(section)"),
             EditableBlock(id: EditableBlock.newID(), kind: .paragraph, markdown: "")]
        }
        return EditableDocument(kindID: kind.id, title: title, blocks: blocks)
    }

    static func headingText(_ markdown: String) -> String {
        let firstLine = markdown.split(separator: "\n", omittingEmptySubsequences: false).first ?? ""
        return firstLine.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
    }

    static func firstWords(_ markdown: String) -> String {
        let words = markdown.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty else { return "(empty)" }
        let kept = words.prefix(partLabelWordLimit).joined(separator: " ")
        return words.count > partLabelWordLimit ? kept + "…" : kept
    }
}
