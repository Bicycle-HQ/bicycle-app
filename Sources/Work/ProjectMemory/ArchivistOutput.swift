import Base
import Runtime
import KnowledgeBase
import Foundation

/// Resolves to `path:line-line`, a commit hash, a URL, or a command and its output line.
public struct ArchivistCitation: Sendable, Equatable {
    public let marker: Int
    public let reference: String

    public init(marker: Int, reference: String) {
        self.marker = marker
        self.reference = reference
    }
}

public struct ArchivistRecord: Sendable, Equatable {
    public let jobID: String
    public let title: String
    public let asked: String
    public let did: String
    public let how: String
    public let why: String
    public let found: String
    public let changed: String
    public let open: String
    public let citations: [ArchivistCitation]
    /// Kept inside the record file, not as separate sources.
    public var nextQuestions: [ArchivistAnswer] = []
}

/// Answered from evidence, or marked a gap with the reason.
public struct ArchivistAnswer: Sendable, Equatable {
    public let question: String
    public let answer: String
    public let gap: Bool
    public let gapReason: String
    public let citations: [ArchivistCitation]
}

/// Revises an earlier record, by its `record:<job>` id, that this job made wrong.
public struct ArchivistUpdate: Sendable, Equatable {
    public let id: String
    public let title: String
    public let markdown: String
}

public enum ArchivistOutputError: Error, LocalizedError, Equatable {
    case notJSON(String)
    case missing(String)
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case let .notJSON(snippet): "the answer is not JSON: \(snippet)"
        case let .missing(field): "the answer has no \(field)"
        case let .malformed(detail): "the answer is malformed: \(detail)"
        }
    }
}

public struct ArchivistOutput: Sendable, Equatable {
    public let records: [ArchivistRecord]
    public let updates: [ArchivistUpdate]

    public static let maxNextQuestions = 8

    /// A malformed record fails the whole answer, so a bad run writes nothing; a malformed next question is dropped.
    public static func parse(_ text: String) -> Result<ArchivistOutput, ArchivistOutputError> {
        let object: [String: Any]
        switch ArchivistJSON.object(text) {
        case let .success(value): object = value
        case let .failure(error): return .failure(error)
        }
        guard let rawRecords = object["records"] else { return .failure(.missing("records")) }
        guard let recordObjects = rawRecords as? [[String: Any]] else {
            return .failure(.malformed("records is not a list of objects"))
        }
        var records: [ArchivistRecord] = []
        for (index, raw) in recordObjects.enumerated() {
            let jobID = ArchivistJSON.string(raw["job_id"])
            let title = ArchivistJSON.string(raw["title"])
            guard !jobID.isEmpty else { return .failure(.malformed("record \(index + 1) has no job_id")) }
            guard !title.isEmpty else { return .failure(.malformed("record \(index + 1) has no title")) }
            let did = ArchivistJSON.string(raw["did"])
            let found = ArchivistJSON.string(raw["found"])
            guard !did.isEmpty || !found.isEmpty else {
                return .failure(.malformed("record \(index + 1) says neither what was done nor what was found"))
            }
            records.append(ArchivistRecord(
                jobID: jobID, title: title, asked: ArchivistJSON.string(raw["asked"]), did: did,
                how: ArchivistJSON.string(raw["how"]), why: ArchivistJSON.string(raw["why"]), found: found,
                changed: ArchivistJSON.string(raw["changed"]), open: ArchivistJSON.string(raw["open"]),
                citations: ArchivistJSON.citations(raw["citations"]),
                nextQuestions: Array(ArchivistJSON.answers(raw["next_questions"]).prefix(maxNextQuestions))))
        }
        let updates = (object["updates"] as? [[String: Any]] ?? []).compactMap { raw -> ArchivistUpdate? in
            let id = ArchivistJSON.string(raw["id"])
            let markdown = ArchivistJSON.string(raw["markdown"])
            guard !id.isEmpty, !markdown.isEmpty else { return nil }
            return ArchivistUpdate(id: id, title: ArchivistJSON.string(raw["title"]), markdown: markdown)
        }
        return .success(ArchivistOutput(records: records, updates: updates))
    }

    // MARK: - Schema

    /// Strict (closed keys, every property required) because `codex exec --output-schema` accepts nothing else.
    public static let jobSchemaJSON: String = ArchivistJSON.encode([
        "type": "object",
        "additionalProperties": false,
        "required": ["records", "updates"],
        "properties": [
            "records": ["type": "array", "items": ArchivistJSON.object(required: [
                "job_id": ArchivistJSON.text("The job's id, exactly as given."),
                "title": ArchivistJSON.text("A specific title naming what the job was about."),
                "asked": ArchivistJSON.text("The person's words and what they meant, resolved from the conversation."),
                "did": ArchivistJSON.text("Every step, in order: files read, searches, commands, edits, commits, pages fetched."),
                "how": ArchivistJSON.text("The approach and tools, and anything that failed first."),
                "why": ArchivistJSON.text("The reasons for the choices made."),
                "found": ArchivistJSON.text("Every finding, stated plainly, each with its [n] evidence."),
                "changed": ArchivistJSON.text("For write jobs, each file changed and how, with the commit. Empty otherwise."),
                "open": ArchivistJSON.text("What is unresolved or left to do."),
                "citations": ArchivistJSON.citationsSchema,
                "next_questions": ["type": "array", "items": ArchivistJSON.answerSchema],
            ])],
            "updates": ["type": "array", "items": ArchivistJSON.object(required: [
                "id": ArchivistJSON.text("The id of the earlier record, as listed, e.g. record:<job>."),
                "title": ArchivistJSON.text("The record's title after the revision."),
                "markdown": ArchivistJSON.text("The whole revised record, in Markdown, with its citations."),
            ])],
        ],
    ])
}

public enum ArchivistOverviewOutput {
    /// Fails on an empty overview.
    public static func parse(_ text: String) -> Result<String, ArchivistOutputError> {
        switch ArchivistJSON.object(text) {
        case let .failure(error): return .failure(error)
        case let .success(object):
            let markdown = ArchivistJSON.string(object["markdown"])
            guard !markdown.isEmpty else { return .failure(.missing("markdown")) }
            return .success(markdown)
        }
    }

    public static let schemaJSON: String = ArchivistJSON.encode([
        "type": "object",
        "additionalProperties": false,
        "required": ["markdown"],
        "properties": [
            "markdown": ArchivistJSON.text("The whole project overview, in Markdown, every claim citing path:line or a commit."),
        ],
    ])
}

enum ArchivistJSON {
    /// Tolerates a Markdown code fence around the object.
    static func object(_ text: String) -> Result<[String: Any], ArchivistOutputError> {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("```") {
            if let newline = body.firstIndex(of: "\n") { body = String(body[body.index(after: newline)...]) }
            if body.hasSuffix("```") { body = String(body.dropLast(3)) }
        }
        guard let data = body.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) else {
            return .failure(.notJSON(String(text.prefix(120))))
        }
        guard let object = parsed as? [String: Any] else { return .failure(.malformed("not a JSON object")) }
        return .success(object)
    }

    static func string(_ value: Any?) -> String {
        (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func citations(_ value: Any?) -> [ArchivistCitation] {
        (value as? [[String: Any]] ?? []).compactMap { raw in
            let reference = string(raw["reference"])
            guard !reference.isEmpty else { return nil }
            let marker = (raw["marker"] as? Int) ?? Int(string(raw["marker"])) ?? 0
            return ArchivistCitation(marker: marker, reference: reference)
        }
    }

    static func answers(_ value: Any?) -> [ArchivistAnswer] {
        (value as? [[String: Any]] ?? []).compactMap { raw in
            let question = string(raw["question"])
            let answer = string(raw["answer"])
            let gap = (raw["gap"] as? Bool) ?? false
            guard !question.isEmpty, gap || !answer.isEmpty else { return nil }
            return ArchivistAnswer(question: question, answer: answer, gap: gap,
                                   gapReason: string(raw["gap_reason"]), citations: citations(raw["citations"]))
        }
    }

    static func text(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    static func object(required properties: [String: Any]) -> [String: Any] {
        ["type": "object", "additionalProperties": false, "required": properties.keys.sorted(),
         "properties": properties]
    }

    static var citationsSchema: [String: Any] {
        [
            "type": "array",
            "items": object(required: [
                "marker": ["type": "integer", "description": "The n of the inline [n] marker."],
                "reference": text("path:line-line, a commit hash, a URL, or a command and the output line it showed."),
            ]),
        ]
    }

    static var answerSchema: [String: Any] {
        object(required: [
            "question": text("The question as the person would say it aloud."),
            "answer": text("The grounded answer with [n] markers, checked by reading. Empty for a gap."),
            "gap": ["type": "boolean", "description": "True when it could not be answered from evidence."],
            "gap_reason": text("Why it could not be answered. Empty when answered."),
            "citations": citationsSchema,
        ])
    }

    static func encode(_ schema: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Markdown

public enum ArchivistMarkdown {
    public static func record(_ record: ArchivistRecord, job: BackgroundJobResult) -> String {
        var lines = ["# \(record.title)", ""]
        lines.append("\(kindName(job.kind)) \(job.jobID), finished \(timestamp(job.finishedAt)).")
        let sections: [(String, String)] = [
            ("Asked", record.asked), ("Did", record.did), ("How", record.how), ("Why", record.why),
            ("Found", record.found), ("Changed", record.changed.isEmpty ? "Nothing was changed." : record.changed),
            ("Open", record.open),
        ]
        for (heading, body) in sections {
            lines += ["", "## \(heading)", "", body.isEmpty ? "(not stated)" : body]
        }
        lines += ["", "## Citations", ""] + citationLines(record.citations)
        if !record.nextQuestions.isEmpty {
            lines += ["", "## Likely next questions"]
            for next in record.nextQuestions {
                lines += ["", "### \(next.question)", ""]
                if next.gap {
                    lines.append("Gap: \(next.gapReason.isEmpty ? "it could not be answered from evidence." : next.gapReason)")
                    if !next.answer.isEmpty { lines += ["", next.answer] }
                } else {
                    lines.append(next.answer)
                }
                if !next.citations.isEmpty { lines += [""] + citationLines(next.citations) }
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func answer(_ answer: ArchivistAnswer) -> String {
        var lines = ["# \(answer.question)", ""]
        if answer.gap {
            lines.append("Gap: \(answer.gapReason.isEmpty ? "it could not be answered from evidence." : answer.gapReason)")
            if !answer.answer.isEmpty { lines += ["", answer.answer] }
        } else {
            lines.append(answer.answer)
        }
        lines += ["", "## Citations", ""] + citationLines(answer.citations)
        return lines.joined(separator: "\n") + "\n"
    }

    static func citationLines(_ citations: [ArchivistCitation]) -> [String] {
        citations.isEmpty ? ["(none)"] : citations.map { "[\($0.marker)] \($0.reference)" }
    }

    static func kindName(_ kind: BackgroundJobResult.Kind) -> String {
        switch kind {
        case .dispatch: "Dispatched job"
        case .typed: "Typed turn"
        case .lookup: "Lookup"
        }
    }

    static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        return formatter.string(from: date)
    }
}
