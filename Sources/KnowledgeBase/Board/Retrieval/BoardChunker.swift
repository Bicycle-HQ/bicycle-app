import Base
import Foundation

/// Overlapping passages: paragraphs whole where they fit, else cut at sentences, then words. Overlap keeps straddling facts whole.
public struct BoardChunker: Sendable, Equatable {
    public let targetCharacters: Int
    /// Overlap included.
    public let maximumCharacters: Int
    public let overlapCharacters: Int

    public init(targetCharacters: Int = 700, maximumCharacters: Int = 900, overlapCharacters: Int = 120) {
        self.targetCharacters = targetCharacters
        self.maximumCharacters = max(maximumCharacters, 64)
        self.overlapCharacters = min(overlapCharacters, self.maximumCharacters / 4)
    }

    public static let standard = BoardChunker()

    public func chunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        for (unit, startsParagraph) in units(text) {
            if current.isEmpty {
                current = unit
                continue
            }
            let separator = startsParagraph ? "\n\n" : " "
            if current.count >= targetCharacters
                || current.count + separator.count + unit.count > maximumCharacters {
                chunks.append(current)
                let overlap = tail(of: current)
                current = !overlap.isEmpty && overlap.count + 1 + unit.count <= maximumCharacters
                    ? overlap + " " + unit
                    : unit
            } else {
                current += separator + unit
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// Each chunk opens with `label › heading chain` so a mid-document passage says what it is
    /// about. Short sections group to `targetCharacters`.
    public func headedChunks(_ text: String, label: String, omittingTitle: String? = nil) -> [String] {
        struct Section { var chain: [String]; var lines: [String]; var hasBody: Bool }
        var sections: [Section] = []
        var stack: [(level: Int, title: String)] = []
        var current = Section(chain: [], lines: [], hasBody: false)
        var inFence = false
        for line in text.components(separatedBy: .newlines) {
            // A `#` line inside a fenced code block is a comment, not a heading.
            let fence = line.trimmingCharacters(in: .whitespaces)
            if fence.hasPrefix("```") || fence.hasPrefix("~~~") { inFence.toggle() }
            if !inFence, let heading = Self.heading(line) {
                var carried: [String] = []
                if current.hasBody {
                    sections.append(current)
                } else {
                    carried = current.lines
                }
                while let last = stack.last, last.level >= heading.level { stack.removeLast() }
                stack.append(heading)
                let chain = stack.filter { !($0.level == 1 && $0.title == omittingTitle) }.map(\.title)
                current = Section(chain: chain, lines: carried + [line], hasBody: false)
            } else {
                current.lines.append(line)
                if !line.trimmingCharacters(in: .whitespaces).isEmpty { current.hasBody = true }
            }
        }
        if current.lines.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            sections.append(current)
        }

        var groups: [Section] = []
        for section in sections {
            let size = section.lines.reduce(0) { $0 + $1.count + 1 }
            if var last = groups.last, last.lines.reduce(0, { $0 + $1.count + 1 }) + size < targetCharacters {
                last.lines += [""] + section.lines
                groups[groups.count - 1] = last
            } else {
                groups.append(section)
            }
        }

        var result: [String] = []
        for group in groups {
            let heading = String(([label] + group.chain).joined(separator: " › ").prefix(240))
            result += chunks(group.lines.joined(separator: "\n")).map { "\(heading)\n\($0)" }
        }
        return result
    }

    private static func heading(_ line: String) -> (level: Int, title: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        let title = rest.trimmingCharacters(in: .whitespaces)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (hashes, title)
    }

    private func units(_ text: String) -> [(String, Bool)] {
        var paragraphs: [String] = []
        var lines: [String] = []
        func closeParagraph() {
            let paragraph = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !paragraph.isEmpty { paragraphs.append(paragraph) }
            lines = []
        }
        for line in text.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { closeParagraph(); continue }
            if trimmed.hasPrefix("#") { closeParagraph() }
            lines.append(trimmed)
        }
        closeParagraph()

        var units: [(String, Bool)] = []
        for paragraph in paragraphs {
            if paragraph.count <= maximumCharacters {
                units.append((paragraph, true))
                continue
            }
            var first = true
            for sentence in sentences(paragraph) {
                for piece in sentence.count <= maximumCharacters ? [sentence] : words(sentence) {
                    units.append((piece, first))
                    first = false
                }
            }
        }
        return units
    }

    private func sentences(_ paragraph: String) -> [String] {
        #if os(WASI)
        // corelibs Foundation has no sentence enumeration.
        let sentences = SourceRecord.sentences(paragraph)
        #else
        var sentences: [String] = []
        paragraph.enumerateSubstrings(in: paragraph.startIndex..<paragraph.endIndex,
                                      options: .bySentences) { substring, _, _, _ in
            let sentence = (substring ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { sentences.append(sentence) }
        }
        #endif
        return sentences.isEmpty ? [paragraph] : sentences
    }

    private func words(_ sentence: String) -> [String] {
        var pieces: [String] = []
        var current = ""
        for word in sentence.split(whereSeparator: \.isWhitespace).map(String.init) {
            var word = word
            while word.count > maximumCharacters {
                if !current.isEmpty { pieces.append(current); current = "" }
                pieces.append(String(word.prefix(maximumCharacters)))
                word = String(word.dropFirst(maximumCharacters))
            }
            if current.isEmpty { current = word }
            else if current.count + 1 + word.count <= maximumCharacters { current += " " + word }
            else { pieces.append(current); current = word }
        }
        if !current.isEmpty { pieces.append(current) }
        return pieces
    }

    private func tail(of chunk: String) -> String {
        guard overlapCharacters > 0, chunk.count > overlapCharacters else { return "" }
        let raw = chunk.suffix(overlapCharacters)
        guard let space = raw.firstIndex(where: \.isWhitespace) else { return "" }
        return raw[space...].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
