import Foundation

/// A streamed openui-lang document inside an island. `anchor` ties it to another island.
public struct IslandDocument: Codable, Equatable, Sendable {
    /// Person-selected inputs for one scenario. The schema key is opaque; native code never interprets document formulas.
    public struct ScenarioState: Codable, Equatable, Sendable {
        public var statementID: String
        public var schemaKey: String
        public var values: [String: Double]
        public init(statementID: String, schemaKey: String, values: [String: Double]) {
            self.statementID = statementID; self.schemaKey = schemaKey; self.values = values
        }
    }
    /// `failed` carries the reason a person reading the island needs.
    public enum Status: Codable, Equatable, Sendable {
        case streaming
        case complete
        case failed(reason: String)
    }

    /// `activity`: a live agent run that keeps streaming. `authored`: a one-shot write by a specific job and model.
    public enum Source: Codable, Equatable, Sendable {
        case activity(runID: UUID)
        case authored(jobID: UUID, model: String)
    }

    /// Whether an answer can be written into this document: authored and not being written.
    public var takesAnswer: Bool {
        guard case .authored = source else { return false }
        return status != .streaming
    }

    public struct Anchor: Codable, Equatable, Sendable {
        public var islandID: String
        public var block: String?

        public init(islandID: String, block: String?) {
            self.islandID = islandID
            self.block = block
        }
    }

    /// A question answered into this document. `revision` lines it up with its journal row.
    public struct Amendment: Codable, Equatable, Sendable {
        public var jobID: String
        public var question: String
        public var anchorBlockID: String?
        public var revision: Int
        public var at: Date
        public var closedByAgent: Bool
        /// Section anchors this amendment added, so a later deep fill names only those. `nil` on older rows.
        public var addedSections: [String]?

        public init(
            jobID: String, question: String, anchorBlockID: String?,
            revision: Int, at: Date, closedByAgent: Bool, addedSections: [String]? = nil
        ) {
            self.addedSections = addedSections
            self.jobID = jobID
            self.question = question
            self.anchorBlockID = anchorBlockID
            self.revision = revision
            self.at = at
            self.closedByAgent = closedByAgent
        }

        private enum CodingKeys: String, CodingKey {
            case jobID, question, anchorBlockID, revision, at, closedByAgent, addedSections
        }

        /// ISO-8601 so people and other tools can read journal rows. A fresh formatter per call: it is not `Sendable`.
        private static func formatter() -> ISO8601DateFormatter {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return formatter
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            jobID = try container.decode(String.self, forKey: .jobID)
            question = try container.decode(String.self, forKey: .question)
            anchorBlockID = try container.decodeIfPresent(String.self, forKey: .anchorBlockID)
            revision = try container.decode(Int.self, forKey: .revision)
            closedByAgent = try container.decodeIfPresent(Bool.self, forKey: .closedByAgent) ?? false
            addedSections = try container.decodeIfPresent([String].self, forKey: .addedSections)

            let stamp = try container.decode(String.self, forKey: .at)
            // Fractional seconds (what we write), then whole seconds (common third-party form).
            guard let at = Self.formatter().date(from: stamp)
                    ?? ISO8601DateFormatter().date(from: stamp) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .at, in: container, debugDescription: "not an ISO-8601 stamp: \(stamp)"
                )
            }
            self.at = at
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(jobID, forKey: .jobID)
            try container.encode(question, forKey: .question)
            try container.encodeIfPresent(anchorBlockID, forKey: .anchorBlockID)
            try container.encode(revision, forKey: .revision)
            try container.encode(Self.formatter().string(from: at), forKey: .at)
            try container.encode(closedByAgent, forKey: .closedByAgent)
            try container.encodeIfPresent(addedSections, forKey: .addedSections)
        }
    }

    public var kind: String
    public var text: String
    public var revision: Int
    public var status: Status
    public var source: Source
    public var parentIslandID: String?
    public var anchor: Anchor?
    public var spoken: String?
    public var amendments: [Amendment] = []
    public var scenarios: [ScenarioState] = []
    /// On a voice-turn island, the voice's heard words, shown above the author's blocks. The author never reads it.
    public var voiceWords: String?

    public init(
        kind: String = "openui",
        text: String = "",
        revision: Int = 0,
        status: Status = .streaming,
        source: Source,
        parentIslandID: String? = nil,
        anchor: Anchor? = nil,
        spoken: String? = nil,
        amendments: [Amendment] = [], scenarios: [ScenarioState] = [],
        voiceWords: String? = nil
    ) {
        self.kind = kind
        self.text = text
        self.revision = revision
        self.status = status
        self.source = source
        self.parentIslandID = parentIslandID
        self.anchor = anchor
        self.spoken = spoken
        self.amendments = amendments
        self.scenarios = scenarios
        self.voiceWords = voiceWords
    }

    private enum CodingKeys: String, CodingKey {
        case kind, text, revision, status, source, parentIslandID, anchor, spoken, amendments, scenarios
        case voiceWords
    }

    /// Hand-written because older documents have no `amendments` key.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(String.self, forKey: .kind)
        text = try container.decode(String.self, forKey: .text)
        revision = try container.decode(Int.self, forKey: .revision)
        status = try container.decode(Status.self, forKey: .status)
        source = try container.decode(Source.self, forKey: .source)
        parentIslandID = try container.decodeIfPresent(String.self, forKey: .parentIslandID)
        anchor = try container.decodeIfPresent(Anchor.self, forKey: .anchor)
        spoken = try container.decodeIfPresent(String.self, forKey: .spoken)
        amendments = try container.decodeIfPresent([Amendment].self, forKey: .amendments) ?? []
        scenarios = try container.decodeIfPresent([ScenarioState].self, forKey: .scenarios) ?? []
        voiceWords = try container.decodeIfPresent(String.self, forKey: .voiceWords)
    }

    public static let voiceWordsID = "canvasVoiceWords"

    /// `text` with the voice's words as the root's first block. With no complete root line yet, the words alone.
    public var renderedText: String {
        guard let words = voiceWords?.trimmingCharacters(in: .whitespacesAndNewlines), !words.isEmpty else {
            return text
        }
        return OpenUILang.leadingRootChild(
            Self.voiceWordsID,
            statement: OpenUILang.statement(Self.voiceWordsID, "TextContent(\(OpenUILang.string(words)))"),
            in: text)
    }

    /// Blanks the first `CardHeader` title when it matches the island bar title. At render: others read the header title.
    public func renderedText(islandTitle: String?) -> String {
        let text = renderedText
        guard let islandTitle, !Self.titleKey(islandTitle).isEmpty else { return text }
        var lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            guard let equals = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: equals)...]
            guard value.trimmingCharacters(in: .whitespaces).hasPrefix("CardHeader(") else { continue }
            guard let open = value.range(of: "CardHeader(")?.upperBound,
                  let literal = Self.leadingStringLiteral(in: line[open...]),
                  Self.titleKey(literal.value) == Self.titleKey(islandTitle) else { return text }
            lines[index] = line.replacingCharacters(in: literal.range, with: "\"\"")
            return lines.joined(separator: "\n")
        }
        return text
    }

    private static func titleKey(_ title: String) -> String {
        title.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The decoded leading string argument and its source range (quotes included); `nil` if not a string literal.
    private static func leadingStringLiteral(in text: Substring) -> (value: String, range: Range<String.Index>)? {
        guard let start = text.firstIndex(where: { !$0.isWhitespace }), text[start] == "\"" else { return nil }
        var index = text.index(after: start)
        var escaped = false
        while index < text.endIndex {
            let character = text[index]
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                let end = text.index(after: index)
                guard let value = try? JSONDecoder().decode(String.self, from: Data(text[start..<end].utf8))
                else { return nil }
                return (value, start..<end)
            }
            index = text.index(after: index)
        }
        return nil
    }

    /// Replaces `text` when the writing process went away before `.complete` or `.failed`.
    // `Callout` takes three positional arguments (variant, title, message); see CONTRACT.md.
    public static let interruptedText: String = """
    root = Card([h, c])
    h = CardHeader("Interrupted", "The stream ended before this document finished.")
    c = Callout("warning", "Interrupted", "Relaunch happened while this was being written. Ask again to regenerate it.")
    """
}
