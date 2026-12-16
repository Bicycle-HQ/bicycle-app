import Base
import Runtime
import KnowledgeBase
import Foundation

/// Parses the manager's tagged answer (`<disk>`, `<entry>`, `<remove>`, `<reasons>`). Tags, not JSON: long prose in JSON strings breaks on one missed escape.
/// All or nothing, so a truncated answer never overwrites a whole memory. Text outside tags is ignored.
public struct MemoryManagerOutput: Sendable, Equatable {

    public struct Entry: Sendable, Equatable {
        public let id: String
        public let source: String
        public let text: String

        public init(id: String, source: String, text: String) {
            self.id = id
            self.source = source
            self.text = text
        }
    }

    public enum ParseError: Error, Sendable, Equatable, LocalizedError {
        /// A memory with no big picture is not one the voice agent can answer from.
        case emptyDisk
        /// What an answer cut off at the output limit looks like.
        case unclosedTag(String)
        case malformedEntry(String)
        /// Means the reply ignored the format, so it fails rather than saving nothing.
        case emptyAnswer

        public var errorDescription: String? {
            switch self {
            case .emptyDisk: "the answer's <disk> is empty"
            case let .unclosedTag(tag): "the answer's <\(tag)> is never closed"
            case let .malformedEntry(detail): "an <entry> is malformed: \(detail)"
            case .emptyAnswer: "the answer changed nothing"
            }
        }
    }

    /// nil means the big picture did not change.
    public let disk: String?
    public let entries: [Entry]
    public let removals: [String]
    /// For the trace only; never saved into the memory.
    public let reasons: String

    public init(disk: String?, entries: [Entry], removals: [String] = [], reasons: String) {
        self.disk = disk
        self.entries = entries
        self.removals = removals
        self.reasons = reasons
    }

    public static func parse(_ text: String) -> Result<MemoryManagerOutput, ParseError> {
        var disk: String?
        var cursor = text.startIndex

        if let diskOpen = text.range(of: "<disk>") {
            guard let diskClose = text.range(of: "</disk>", range: diskOpen.upperBound..<text.endIndex) else {
                return .failure(.unclosedTag("disk"))
            }
            let written = trimmed(text[diskOpen.upperBound..<diskClose.lowerBound])
            guard !written.isEmpty else { return .failure(.emptyDisk) }
            disk = written
            cursor = diskClose.upperBound
        }

        var entries: [Entry] = []
        var removals: [String] = []
        var reasons = ""

        while cursor < text.endIndex {
            let rest = cursor..<text.endIndex
            let nextEntry = text.range(of: "<entry", range: rest)
            let nextRemove = text.range(of: "<remove", range: rest)
            let nextReasons = text.range(of: "<reasons>", range: rest)
            let openers = [nextEntry, nextRemove, nextReasons].compactMap { $0 }
            guard let first = openers.min(by: { $0.lowerBound < $1.lowerBound }) else { break }

            if first == nextReasons {
                guard let reasonsClose = text.range(of: "</reasons>",
                                                    range: first.upperBound..<text.endIndex) else {
                    return .failure(.unclosedTag("reasons"))
                }
                if reasons.isEmpty {
                    reasons = trimmed(text[first.upperBound..<reasonsClose.lowerBound])
                }
                cursor = reasonsClose.upperBound
                continue
            }

            let tag = first == nextEntry ? "entry" : "remove"
            guard let tagEnd = text.range(of: ">", range: first.upperBound..<text.endIndex) else {
                return .failure(.unclosedTag(tag))
            }
            let attributes = String(text[first.upperBound..<tagEnd.lowerBound])
            guard let id = attribute("id", in: attributes), !id.isEmpty else {
                return .failure(.malformedEntry("no id in <\(tag)\(attributes)>"))
            }

            if tag == "remove" {
                removals.append(id)
                cursor = tagEnd.upperBound
                continue
            }
            guard let entryClose = text.range(of: "</entry>", range: tagEnd.upperBound..<text.endIndex) else {
                return .failure(.unclosedTag("entry"))
            }
            entries.append(Entry(
                id: id,
                source: attribute("source", in: attributes) ?? "",
                text: trimmed(text[tagEnd.upperBound..<entryClose.lowerBound])
            ))
            cursor = entryClose.upperBound
        }

        guard disk != nil || !entries.isEmpty || !removals.isEmpty else { return .failure(.emptyAnswer) }
        return .success(MemoryManagerOutput(disk: disk, entries: entries, removals: removals, reasons: reasons))
    }

    /// The name must start the text or follow whitespace, so `id` does not match inside `valid="…"`.
    private static func attribute(_ name: String, in attributes: String) -> String? {
        var searchStart = attributes.startIndex
        let needle = name + "=\""
        while let found = attributes.range(of: needle, range: searchStart..<attributes.endIndex) {
            let boundary = found.lowerBound == attributes.startIndex
                || attributes[attributes.index(before: found.lowerBound)].isWhitespace
            if boundary {
                guard let close = attributes.range(of: "\"", range: found.upperBound..<attributes.endIndex) else {
                    return nil
                }
                return String(attributes[found.upperBound..<close.lowerBound])
            }
            searchStart = found.upperBound
        }
        return nil
    }

    private static func trimmed(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
