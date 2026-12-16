import Foundation
import KnowledgeBase

// MARK: - Parsing and validation

extension KnowledgeBaseAnswer {
    /// The outcome of reading an answer's text.
    public struct Parsed: Sendable {
        /// The answer, when it parsed, matched the schema and passed the
        /// contract checks. Slugs are normalized and duplicates dropped.
        public let answer: KnowledgeBaseAnswer?
        /// Why it was rejected (empty when `answer` is set).
        public let errors: [String]
        /// Logged, never rejected: normalized slugs, missing headings, no
        /// `path:line` citation, more than 15 subsystems.
        public let soft: [String]
    }


    /// The JSON object in an agent's text: the bare text, a fenced block, or the first `{` to the last `}`.
    /// The error says why none parsed.
    public static func extractJSON(_ text: String) -> (object: [String: Any]?, error: String?) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var candidates = [trimmed]
        if trimmed.hasPrefix("```") {
            var lines = trimmed.components(separatedBy: "\n")
            lines.removeFirst()
            if let last = lines.last, last.trimmingCharacters(in: .whitespaces).hasPrefix("```") { lines.removeLast() }
            candidates.append(lines.joined(separator: "\n"))
        }
        if let open = trimmed.firstIndex(of: "{"), let close = trimmed.lastIndex(of: "}"), open < close {
            candidates.append(String(trimmed[open...close]))
        }
        var last: String?
        for candidate in candidates {
            do {
                let value = try JSONSerialization.jsonObject(with: Data(candidate.utf8), options: [.fragmentsAllowed])
                if let object = value as? [String: Any] { return (object, nil) }
                last = "the answer is JSON but not an object"
            } catch {
                last = "JSON does not parse: \(error.localizedDescription)"
            }
        }
        return (nil, last ?? "no JSON object in the answer")
    }

    /// Extracts the JSON, checks it against `KnowledgeBasePrompt.schema`, decodes it and applies the contract checks for `mode`.
    /// `currentSlugs` (patch runs) holds the current subsystem and flow slugs, keyed "subsystems" and "flows".
    public static func parse(_ text: String, mode: KnowledgeBaseRunMode,
                             currentSlugs: [String: Set<String>]? = nil) -> Parsed {
        let extracted = extractJSON(text)
        guard let object = extracted.object else {
            return Parsed(answer: nil, errors: [extracted.error ?? "no JSON object in the answer"], soft: [])
        }
        let schemaErrors = Self.schemaErrors(object, schema: KnowledgeBasePrompt.schemaObject, path: "$")
        if !schemaErrors.isEmpty { return Parsed(answer: nil, errors: schemaErrors, soft: []) }
        let decoded: KnowledgeBaseAnswer
        do {
            let data = try JSONSerialization.data(withJSONObject: object)
            decoded = try JSONDecoder().decode(KnowledgeBaseAnswer.self, from: data)
        } catch {
            return Parsed(answer: nil, errors: ["the answer does not decode: \(error)"], soft: [])
        }
        var answer = decoded
        let (errors, soft) = answer.validate(mode: mode, currentSlugs: currentSlugs)
        return Parsed(answer: errors.isEmpty ? answer : nil, errors: errors, soft: soft)
    }

    /// The plan §6.2 checks. Normalizes slugs and drops duplicates in place
    /// (the first wins). Returns (errors, soft checks).
    public mutating func validate(mode: KnowledgeBaseRunMode,
                                  currentSlugs: [String: Set<String>]? = nil) -> (errors: [String], soft: [String]) {
        var errors: [String] = []
        var soft: [String] = []
        func normalized(_ documents: [Document], kind: String) -> [Document] {
            var seen = Set<String>()
            var kept: [Document] = []
            for var document in documents {
                let slug = Self.normalizeSlug(document.slug)
                if slug.isEmpty {
                    errors.append("$.\(kind): empty slug for '\(document.title)'")
                    continue
                }
                if slug != document.slug { soft.append("\(kind) slug '\(document.slug)' normalized to '\(slug)'") }
                if seen.contains(slug) {
                    soft.append("\(kind) slug '\(slug)' duplicated; first kept")
                    continue
                }
                seen.insert(slug)
                document.slug = slug
                kept.append(document)
            }
            return kept
        }
        subsystems = normalized(subsystems, kind: "subsystems")
        flows = normalized(flows, kind: "flows")

        if mode != .patch {
            for section in overview.sections
            where (section.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("$.overview.\(section.key): must be a non-empty string in a \(mode.rawValue) run")
            }
            if (l1 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                errors.append("$.l1: must be a non-empty string in a \(mode.rawValue) run")
            }
            if subsystems.isEmpty { errors.append("$.subsystems: at least one subsystem is required") }
            if !removed.subsystems.isEmpty || !removed.flows.isEmpty {
                errors.append("$.removed: must be empty in a \(mode.rawValue) run")
            }
        } else if let currentSlugs {
            for (kind, slugs) in [("subsystems", removed.subsystems), ("flows", removed.flows)] {
                for slug in slugs where !(currentSlugs[kind] ?? []).contains(Self.normalizeSlug(slug)) {
                    errors.append("$.removed.\(kind): '\(slug)' is not a current document")
                }
            }
        }

        let subsystemHeadings = mode == .documents
            ? ["## PURPOSE", "## WHAT IT COVERS", "## KEY DOCUMENTS"]
            : ["## PURPOSE", "## HOW IT WORKS", "## KEY PARTS"]
        let flowHeadings = mode == .documents ? [] : ["## Gates and conditions"]
        for (kind, documents, headings) in [("subsystems", subsystems, subsystemHeadings),
                                            ("flows", flows, flowHeadings)] {
            for document in documents {
                let lower = document.markdown.lowercased()
                let missing = headings.filter { !lower.contains($0.lowercased()) }
                if !missing.isEmpty {
                    soft.append("\(kind)/\(document.slug): missing \(missing.joined(separator: ", "))")
                }
                if mode != .documents, document.markdown.range(of: #":\d+"#, options: .regularExpression) == nil {
                    soft.append("\(kind)/\(document.slug): no path:line citation")
                }
            }
        }
        if subsystems.count > 15 { soft.append("\(subsystems.count) subsystems (more than 15)") }
        return (errors, soft)
    }

    /// The subset of JSON Schema `KnowledgeBasePrompt.schema` uses: `type` (or a list), `required`,
    /// `additionalProperties: false`, `properties`, `items`.
    static func schemaErrors(_ value: Any, schema: [String: Any], path: String) -> [String] {
        var types: [String] = []
        if let one = schema["type"] as? String { types = [one] }
        if let many = schema["type"] as? [String] { types = many }
        func matches(_ type: String) -> Bool {
            switch type {
            case "object": return value is [String: Any]
            case "array": return value is [Any]
            case "string": return value is String
            case "null": return value is NSNull
            default: return true
            }
        }
        if !types.isEmpty, !types.contains(where: matches) {
            return ["\(path): expected \(types.joined(separator: " or ")), got \(Self.typeName(value))"]
        }
        var errors: [String] = []
        if let object = value as? [String: Any] {
            let properties = schema["properties"] as? [String: Any] ?? [:]
            for key in schema["required"] as? [String] ?? [] where object[key] == nil {
                errors.append("\(path): missing key '\(key)'")
            }
            if schema["additionalProperties"] as? Bool == false {
                for key in object.keys.sorted() where properties[key] == nil {
                    errors.append("\(path): unexpected key '\(key)'")
                }
            }
            for key in properties.keys.sorted() {
                if let sub = properties[key] as? [String: Any], let item = object[key] {
                    errors += schemaErrors(item, schema: sub, path: "\(path).\(key)")
                }
            }
        }
        if let array = value as? [Any], let items = schema["items"] as? [String: Any] {
            for (index, item) in array.enumerated() {
                errors += schemaErrors(item, schema: items, path: "\(path)[\(index)]")
            }
        }
        return errors
    }

    private static func typeName(_ value: Any) -> String {
        switch value {
        case is NSNull: "null"
        case is String: "string"
        case is [Any]: "array"
        case is [String: Any]: "object"
        case is NSNumber: "number"
        default: String(describing: type(of: value))
        }
    }
}
