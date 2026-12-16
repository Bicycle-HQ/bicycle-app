import Foundation
import Base

/// One line under a placard's title, built only from what the island holds (no model call). Never
/// repeats the title.
public enum IslandAbout {
    /// Characters, before the placard's own two-line truncation.
    static let maxLength = 160

    public static func line(
        for object: CanvasObject,
        kind: String,
        brief: String? = nil,
        pageTitle: String? = nil
    ) -> String {
        let title = object.label ?? kind
        for candidate in candidates(for: object, brief: brief, pageTitle: pageTitle) {
            let cleaned = clean(candidate)
            guard !cleaned.isEmpty, key(cleaned) != key(title) else { continue }
            return truncated(cleaned)
        }
        return key(kind) == key(title) ? "" : kind
    }

    /// One line per island, rebuilt only when what it reads changes: drawing asks on every frame.
    /// Unchanged strings compare by storage, so a hit costs no scan.
    public final class Memo {
        private struct Inputs: Equatable {
            let label: String?, island: CanvasObject.IslandPayload?, kind: String, brief: String?, pageTitle: String?
        }
        private var lines: [String: (inputs: Inputs, line: String)] = [:]

        public init() {}

        public func line(for object: CanvasObject, kind: String, brief: String?, pageTitle: String?) -> String {
            let inputs = Inputs(label: object.label, island: object.island, kind: kind, brief: brief, pageTitle: pageTitle)
            if let hit = lines[object.id], hit.inputs == inputs { return hit.line }
            let line = IslandAbout.line(for: object, kind: kind, brief: brief, pageTitle: pageTitle)
            lines[object.id] = (inputs, line)
            return line
        }
    }

    // MARK: - Candidates

    private static func candidates(
        for object: CanvasObject, brief: String?, pageTitle: String?
    ) -> [String] {
        var out: [String] = []
        if let brief { out.append(firstSentence(brief)) }
        guard let island = object.island else { return out }

        if let pageTitle { out.append(pageTitle) }
        if let preview = island.preview {
            out.append(contentsOf: addressCandidates(preview.url))
            out.append(preview.title)
        }
        if let url = island.webURL { out.append(contentsOf: addressCandidates(url)) }

        if let editable = island.editable {
            out.append(contentsOf: textCandidates(editable.markdown))
            out.append(editable.title)
        }
        if let document = island.document {
            out.append(contentsOf: openUICandidates(document.text))
        }
        if let pasted = island.pastedText { out.append(contentsOf: textCandidates(pasted)) }
        if let github = island.github, let snapshot = github.snapshot {
            out.append(snapshot.title)
            out.append(contentsOf: textCandidates(snapshot.body))
        }
        if let scene = island.scene { out.append(contentsOf: sceneCandidates(scene.elementsJSON)) }
        if let name = island.imageFilename { out.append(name) }
        return out
    }

    static func addressCandidates(_ url: URL) -> [String] {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        var out: [String] = []
        let queryNames = ["q", "query", "search_query", "search", "p", "text", "k", "keywords"]
        for name in queryNames {
            if let value = components.queryItems?.first(where: { $0.name == name })?.value,
               !value.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(value)
                break
            }
        }
        let segments = url.pathComponents.filter { $0 != "/" && !$0.isEmpty }
        if let last = segments.last(where: { segment in
            // An id or a bare number says nothing a person can read.
            segment.contains(where: \.isLetter) && segment.count > 2
                && !["index.html", "index.htm", "index", "search", "wiki"].contains(segment.lowercased())
        }) {
            var words = last.removingPercentEncoding ?? last
            if let dot = words.lastIndex(of: "."), words.distance(from: dot, to: words.endIndex) <= 5 {
                words = String(words[..<dot])
            }
            words = words.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            if words.contains(" ") || words.count > 3 { out.append(words) }
        }
        return out
    }

    static func textCandidates(_ text: String) -> [String] {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var out: [String] = []
        if let heading = lines.first(where: { $0.hasPrefix("#") }) { out.append(heading) }
        if let prose = lines.first(where: { !$0.hasPrefix("#") && !$0.hasPrefix("|") && !$0.hasPrefix("!") }) {
            out.append(firstSentence(prose))
        }
        return out
    }

    /// Strings with a space read as words, which skips ids, variants and colours.
    static func openUICandidates(_ text: String) -> [String] {
        stringLiterals(in: text, limit: 3) { $0.contains(" ") }.map(firstSentence)
    }

    static func sceneCandidates(_ elementsJSON: String) -> [String] {
        guard let data = elementsJSON.data(using: .utf8),
              let elements = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return elements
            .filter { ($0["type"] as? String) == "text" && ($0["isDeleted"] as? Bool) != true }
            .compactMap { element -> (y: Double, text: String)? in
                guard let text = element["text"] as? String, !text.isEmpty else { return nil }
                return ((element["y"] as? Double) ?? 0, text)
            }
            .sorted { $0.y < $1.y }
            .prefix(3)
            .map(\.text)
    }

    // MARK: - Text helpers

    /// Stops at `limit` matches: island sources can be large and this runs while drawing.
    private static func stringLiterals(in text: String, limit: Int,
                                       where keep: (String) -> Bool) -> [String] {
        var out: [String] = []
        var current = ""
        var inString = false
        var escaped = false
        for char in text {
            if inString {
                if escaped {
                    current.append(char == "n" ? " " : char)
                    escaped = false
                } else if char == "\\" {
                    escaped = true
                } else if char == "\"" {
                    if keep(current) {
                        out.append(current)
                        if out.count == limit { return out }
                    }
                    current = ""
                    inString = false
                } else {
                    current.append(char)
                }
            } else if char == "\"" {
                inString = true
            }
        }
        return out
    }

    private static func firstSentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var index = trimmed.startIndex
        while index < trimmed.endIndex {
            let next = trimmed.index(after: index)
            if ".!?".contains(trimmed[index]), next == trimmed.endIndex || trimmed[next] == " " {
                return String(trimmed[...index])
            }
            index = next
        }
        return trimmed
    }

    static func clean(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let first = line.first, "#>-*+".contains(first) {
            line.removeFirst()
            line = line.trimmingCharacters(in: .whitespaces)
        }
        line = line.replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        return line.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func key(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func truncated(_ text: String) -> String {
        guard text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
