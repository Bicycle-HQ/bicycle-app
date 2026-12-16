import Foundation
import Synchronization

// One source a pack teaches from (paper, article, PR diff): its units, its text in chunks, and a
// lexical index. Names no pack. Pure: no model, no file reads outside `SourceRecordStore`.

/// A place a claim can name: "§3.3", "Fig. 5", "Sources/App/Foo.swift:L12–L40", "PR body: Verification".
public struct SourceUnit: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable, Equatable {
        case section, figure, table, equation, hunk, file, step, module
        /// What the source says was checked (PR verification section, passing CI checks).
        case verified
        case notVerified = "not_verified"
    }

    public var id: String
    public var kind: Kind
    public var label: String
    public var title: String
    public var parent: String?
    /// Span in the saved text, in characters.
    public var start: Int
    public var end: Int
    public var caption: String?
    /// Hunks only: file, new-side lines, added lines, language, diff text.
    public var path: String?
    public var lineStart: Int?
    public var lineEnd: Int?
    public var changed: [Int]?
    public var lang: String?
    public var body: String?
    /// When the source gives it; the caption then holds the same LaTeX between `$$` marks only.
    public var latex: String?

    public init(id: String, kind: Kind, label: String, title: String, parent: String? = nil, start: Int = 0,
                end: Int = 0, caption: String? = nil, path: String? = nil, lineStart: Int? = nil,
                lineEnd: Int? = nil, changed: [Int]? = nil, lang: String? = nil, body: String? = nil,
                latex: String? = nil) {
        self.id = id
        self.kind = kind
        self.label = label
        self.title = title
        self.parent = parent
        self.start = start
        self.end = end
        self.caption = caption
        self.path = path
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.changed = changed
        self.lang = lang
        self.body = body
        self.latex = latex
    }
}

public struct SourceChunk: Sendable, Codable, Equatable {
    public var unit: String
    public var text: String
    public var offset: Int
    public init(unit: String, text: String, offset: Int) {
        self.unit = unit
        self.text = text
        self.offset = offset
    }
}

/// Saved as `record.json`; the index is built on load.
public struct SourceRecordData: Sendable, Codable, Equatable {
    public enum Kind: String, Sendable, Codable, Equatable { case document, diff, transcript, repoMap = "repo-map" }
    /// `doc:<url>`, `pr:<owner/repo#n>@<rev>`, `run:<id>`, `repo:<path>@<sha>`.
    public var id: String
    public var kind: Kind
    public var title: String
    public var authors: [String]
    public var date: String?
    public var ref: String
    public var textPath: String?
    public var passOne: String
    public var units: [SourceUnit]
    public var chunks: [SourceChunk]
    public var method: [String]

    public init(id: String, kind: Kind, title: String, authors: [String] = [], date: String? = nil, ref: String,
                textPath: String? = nil, passOne: String = "", units: [SourceUnit], chunks: [SourceChunk],
                method: [String] = []) {
        self.id = id
        self.kind = kind
        self.title = title
        self.authors = authors
        self.date = date
        self.ref = ref
        self.textPath = textPath
        self.passOne = passOne
        self.units = units
        self.chunks = chunks
        self.method = method
    }
}

/// Equal when ids and unit and chunk counts are (the board snapshot compares them often).
public final class SourceRecord: Sendable, Equatable, CustomStringConvertible {
    public let data: SourceRecordData
    private let index: BM25Index
    private let unitIndex: [String: Int]
    /// Prepared once at build (`SourceMaterialPolicy`).
    public let locatedText: String
    /// For partial material when the source is past the budget.
    private let unitBlocks: [(id: String, label: String, text: String)]

    public init(_ data: SourceRecordData) {
        self.data = data
        self.index = BM25Index(data.chunks.map(\.text))
        var byID: [String: Int] = [:]
        for (offset, unit) in data.units.enumerated() where byID[unit.id] == nil { byID[unit.id] = offset }
        self.unitIndex = byID
        let blocks = Self.unitBlocks(data)
        self.unitBlocks = blocks
        var head: [String] = []
        if !data.authors.isEmpty { head.append("Authors (as the source lists them): " + data.authors.joined(separator: ", ")) }
        if let line = Self.firstPublishedLine(data) { head.append(line) }
        self.locatedText = (head + blocks.map(\.text)).joined(separator: "\n\n")
    }

    private static func unitBlocks(_ data: SourceRecordData) -> [(id: String, label: String, text: String)] {
        var byUnit: [String: [String]] = [:]
        for chunk in data.chunks { byUnit[chunk.unit, default: []].append(chunk.text) }
        var seen = Set<String>()
        return data.units.compactMap { unit in
            guard seen.insert(unit.id).inserted else { return nil }
            let own = byUnit[unit.id]?.joined(separator: "\n") ?? unit.caption ?? unit.body ?? ""
            let text = own.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let head = unit.title.isEmpty || unit.title == unit.label ? unit.label : "\(unit.label) \(unit.title)"
            return (unit.id, unit.label, "[\(head)]\n" + text)
        }
    }

    public static func == (lhs: SourceRecord, rhs: SourceRecord) -> Bool {
        lhs === rhs || (lhs.data.id == rhs.data.id && lhs.data.units.count == rhs.data.units.count
                        && lhs.data.chunks.count == rhs.data.chunks.count)
    }

    public var description: String { "SourceRecord(\(data.id) units=\(data.units.count) chunks=\(data.chunks.count))" }

    public var id: String { data.id }
    public var units: [SourceUnit] { data.units }
    public var isCode: Bool { data.kind == .diff }

    public func unit(_ id: String) -> SourceUnit? { unitIndex[id].map { data.units[$0] } }

    public func units(of kind: SourceUnit.Kind) -> [SourceUnit] { data.units.filter { $0.kind == kind } }

    public var countsLine: String {
        func n(_ kind: SourceUnit.Kind) -> Int { data.units.filter { $0.kind == kind }.count }
        return "units=\(data.units.count) sections=\(n(.section)) figures=\(n(.figure)) tables=\(n(.table))"
            + " equations=\(n(.equation)) files=\(n(.file)) hunks=\(n(.hunk)) verified=\(n(.verified))"
            + " not_verified=\(n(.notVerified)) chunks=\(data.chunks.count) method=\(data.method.count)"
    }

    // MARK: Locators

    public struct Locator: Sendable, Equatable, CustomStringConvertible {
        public enum Kind: String, Sendable { case section = "sec", figure = "fig", table = "tab", equation = "eq", path }
        public var kind: Kind
        /// "3.3", "5", or a path.
        public var value: String
        public var line: Int?
        public var description: String { "\(kind.rawValue):\(value)" + (line.map { ":\($0)" } ?? "") }
    }

    static let numberWords: [String: String] = [
        "one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6", "seven": "7", "eight": "8",
        "nine": "9", "ten": "10", "eleven": "11", "twelve": "12", "first": "1", "second": "2", "third": "3",
    ]

    /// Spoken numbers as digits ("three point three" → "3.3").
    static func normalised(_ text: String) -> String {
        var words = text.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        for index in words.indices {
            let bare = words[index].lowercased().trimmingCharacters(in: .punctuationCharacters)
            if let digit = numberWords[bare] {
                let tail = words[index].hasSuffix("?") || words[index].hasSuffix(".") || words[index].hasSuffix(",")
                    ? String(words[index].last!) : ""
                words[index] = digit + tail
            }
        }
        var joined = words.joined(separator: " ")
        if let regex = try? NSRegularExpression(pattern: #"(\d+) point (\d+)"#) {
            joined = regex.stringByReplacingMatches(in: joined, range: NSRange(joined.startIndex..., in: joined),
                                                    withTemplate: "$1.$2")
        }
        return joined
    }

    private static let locatorPatterns: [(Locator.Kind, String)] = [
        (.equation, #"\b(?:eq(?:uation)?s?\.?)\s*\(?(\d+)\)?"#),
        (.figure, #"\b(?:fig(?:ure)?s?\.?)\s*(\d+)"#),
        (.table, #"\btables?\s*(\d+)"#),
        (.section, #"(?:\bsections?\s*|\bsec\.\s*|§\s*)(\d+(?:\.\d+)*)"#),
    ]

    public static func locators(in text: String) -> [Locator] {
        let text = normalised(text)
        var found: [(Int, Locator)] = []
        let range = NSRange(text.startIndex..., in: text)
        for (kind, pattern) in locatorPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            for match in regex.matches(in: text, range: range) {
                guard let value = Range(match.range(at: 1), in: text).map({ String(text[$0]) }) else { continue }
                found.append((match.range.location, Locator(kind: kind, value: value)))
            }
        }
        if let regex = try? NSRegularExpression(pattern: #"([A-Za-z0-9_./+-]+\.[A-Za-z]{1,6})(?::L?(\d+))?"#) {
            for match in regex.matches(in: text, range: range) {
                guard let path = Range(match.range(at: 1), in: text).map({ String(text[$0]) }),
                      path.contains(where: \.isLetter), !path.hasPrefix("."),
                      !["e.g", "i.e", "et al", "vs."].contains(where: { path.lowercased().hasPrefix($0) }),
                      Self.codeExtensions.contains((path as NSString).pathExtension.lowercased()) else { continue }
                let line = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) }
                found.append((match.range.location, Locator(kind: .path, value: path, line: line)))
            }
        }
        var seen = Set<String>()
        return found.sorted { $0.0 < $1.0 }.map(\.1).filter { seen.insert($0.description).inserted }
    }

    static let codeExtensions: Set<String> = ["swift", "py", "ts", "tsx", "js", "jsx", "go", "rs", "rb", "java", "kt",
                                              "c", "h", "cc", "cpp", "m", "mm", "md", "json", "yml", "yaml", "toml",
                                              "sh", "css", "html", "sql", "php", "cs", "scala", "lua", "txt"]

    /// A locator the record does not hold resolves to nothing (`badLocators`).
    public func locatorUnits(in text: String) -> [SourceUnit] {
        var seen = Set<String>()
        return Self.locators(in: text).compactMap(resolve).filter { seen.insert($0.id).inserted }
    }

    public func resolve(_ locator: Locator) -> SourceUnit? {
        switch locator.kind {
        case .equation: return data.units.first { $0.kind == .equation && $0.id == "eq-\(locator.value)" }
        case .figure: return data.units.first { $0.kind == .figure && $0.id == "fig-\(locator.value)" }
        case .table: return data.units.first { $0.kind == .table && $0.id == "tab-\(locator.value)" }
        case .section: return data.units.first { $0.kind == .section && $0.id == "sec-\(locator.value)" }
        case .path:
            let wanted = locator.value.lowercased()
            let files = data.units.filter { unit in
                guard let path = unit.path?.lowercased() else { return false }
                return path == wanted || path.hasSuffix("/" + wanted)
            }
            if let line = locator.line,
               let hunk = files.first(where: { $0.kind == .hunk && ($0.lineStart ?? 0) <= line && line <= ($0.lineEnd ?? 0) }) {
                return hunk
            }
            return files.first { $0.kind == .file } ?? files.first
        }
    }

    // MARK: Retrieval

    public struct Hit: Sendable, Equatable {
        public enum By: String, Sendable { case locator, lexical, semantic }
        public var unit: SourceUnit
        public var chunk: SourceChunk
        public var score: Double
        public var by: By
        public init(unit: SourceUnit, chunk: SourceChunk, score: Double, by: By) {
            self.unit = unit
            self.chunk = chunk
            self.score = score
            self.by = by
        }
    }

    /// Named units first (their best chunk), then the best chunks by BM25.
    public func hits(_ query: String, limit: Int = 6) -> [Hit] {
        var hits: [Hit] = []
        var taken = Set<Int>()
        var ranked = index.rank(query)
        // A named entity in the question ranks the chunks that contain it first.
        let entities = Self.namedEntities(in: query)
        if !entities.isEmpty {
            for i in data.chunks.indices {
                let lower = data.chunks[i].text.lowercased()
                let matched = entities.filter { lower.contains($0.lowercased()) }.count
                guard matched > 0 else { continue }
                ranked[i] = ((ranked[i] ?? 0) + 1) * (1 + 3 * Double(matched))
            }
        }
        for unit in locatorUnits(in: query) {
            let own = data.chunks.indices.filter { data.chunks[$0].unit == unit.id || isUnder(data.chunks[$0].unit, unit.id) }
            let best = own.max { (ranked[$0] ?? 0, -$0) < (ranked[$1] ?? 0, -$1) }
            if let best, !taken.contains(best) {
                taken.insert(best)
                hits.append(Hit(unit: unit, chunk: data.chunks[best], score: 100, by: .locator))
            } else if best == nil {
                let text = unit.caption ?? unit.title
                hits.append(Hit(unit: unit, chunk: SourceChunk(unit: unit.id, text: text, offset: unit.start),
                                score: 100, by: .locator))
            }
            if hits.count >= limit { return hits }
        }
        for (chunk, score) in ranked.sorted(by: { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value })
        where score > 0 && !taken.contains(chunk) {
            taken.insert(chunk)
            let held = data.chunks[chunk]
            guard let unit = unit(held.unit) else { continue }
            hits.append(Hit(unit: unit, chunk: held, score: score, by: .lexical))
            if hits.count >= limit { break }
        }
        return hits
    }

    private func isUnder(_ child: String, _ parent: String) -> Bool {
        var current = unit(child)?.parent
        var guardCount = 0
        while let id = current, guardCount < 8 {
            if id == parent { return true }
            current = unit(id)?.parent
            guardCount += 1
        }
        return false
    }

    /// Words with an inner capital, capitalised past the first word, or mixing letters and digits.
    public static func namedEntities(in text: String) -> [String] {
        let common: Set<String> = ["i", "how", "what", "why", "when", "where", "which", "who", "can", "could",
                                   "would", "should", "is", "are", "does", "do", "the", "a", "an", "and", "or",
                                   "llm", "llms", "ai", "ok", "okay", "so", "and", "but", "it", "this", "that"]
        var out: [String] = []
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted.subtracting(CharacterSet(charactersIn: "-.")))
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-.")) }.filter { !$0.isEmpty }
        for (index, word) in words.enumerated() where word.count >= 3 && !common.contains(word.lowercased()) {
            let letters = word.contains { $0.isLetter }
            let digits = word.contains { $0.isNumber }
            let innerCap = word.dropFirst().contains { $0.isUppercase }
            let capitalised = word.first?.isUppercase == true && index > 0
            if (letters && digits) || innerCap || capitalised, !out.contains(word) { out.append(word) }
        }
        return out
    }

    public static func locatorsLine(_ text: String) -> String {
        let found = locators(in: text)
        return found.isEmpty ? "none" : found.map(\.description).joined(separator: ",")
    }

    public static func hitsLine(_ hits: [Hit]) -> String {
        hits.isEmpty ? "none" : hits.map { "\($0.unit.label.replacingOccurrences(of: " ", with: ""))"
            + ":\($0.by.rawValue)" + String(format: "@%.1f", $0.score) }.joined(separator: ",")
    }

    /// The whole source when it fits the lane's budget; else whole relevant units with neighbours
    /// (or the overview and reading order with no query) until the budget, plus a left-out line.
    public func material(for query: String?, lane: SourceMaterialPolicy.Lane, hits: [Hit]? = nil) -> SourceMaterial {
        let budget = SourceMaterialPolicy.budget(lane)
        let rule = "The labels in brackets are for locating only: never read a label or a bracket aloud. When it"
            + " helps, name a place in plain words (\"in section 3.3\", \"in figure 5\"). When this material does not"
            + " cover the question, say that this material does not establish it; never say that the source does not say it."
            + (isCode ? "" : " " + Self.formulaRule)
        if locatedText.count <= budget {
            let text = "THE SOURCE \"\(data.title)\" (\(data.ref)), complete: every part of it under its label. " + rule
                + "\n" + locatedText
            return SourceMaterial(text: text, complete: true, units: unitBlocks.map(\.id), leftOut: [], budget: budget)
        }
        var order: [Int] = []
        func add(_ index: Int) { if index >= 0, index < unitBlocks.count, !order.contains(index) { order.append(index) } }
        let found = hits ?? (query.map { self.hits($0, limit: 8) } ?? [])
        for hit in found {
            // A hit on a unit with no text of its own reads its nearest unit that has one.
            var id: String? = hit.unit.id
            var steps = 0
            while let current = id, !unitBlocks.contains(where: { $0.id == current }), steps < 8 {
                id = unit(current)?.parent
                steps += 1
            }
            guard let id, let index = unitBlocks.firstIndex(where: { $0.id == id }) else { continue }
            add(index)
            add(index - 1)
            add(index + 1)
        }
        var parts: [String] = []
        var used = 0
        if found.isEmpty {
            let digest = quickMaterial(cap: budget / 4)
            parts.append("Overview of the source:\n" + digest)
            used += digest.count
            for index in unitBlocks.indices { add(index) }
        }
        var given: [Int] = []
        for index in order {
            let text = unitBlocks[index].text
            guard used + text.count + 2 <= budget else { continue }
            given.append(index)
            used += text.count + 2
        }
        given.sort()
        parts += given.map { unitBlocks[$0].text }
        let leftOut = unitBlocks.indices.filter { !given.contains($0) }.map { unitBlocks[$0].label }
        var text = "PARTS OF THE SOURCE \"\(data.title)\" (\(data.ref)): the source is longer than this call reads,"
            + " so these are whole parts of it that match the question, each with the parts beside it. " + rule
            + "\n" + parts.joined(separator: "\n\n")
        if !leftOut.isEmpty {
            text += "\n\nLEFT OUT of this material (\(leftOut.count) parts): " + leftOut.prefix(60).joined(separator: ", ")
                + (leftOut.count > 60 ? ", …" : "") + ". What they say is not known to you here."
        }
        return SourceMaterial(text: text, complete: false, units: given.map { unitBlocks[$0].id },
                              leftOut: leftOut, budget: budget)
    }

    // A formula is shown, never read.
    public static let formulaRule = "A formula is written in LaTeX between $ or $$ marks. Never read a formula, its"
        + " symbols or its LaTeX aloud: say in one plain sentence what it means, then explain it in words, and say"
        + " that it is on the island. Name a symbol only when the person asks about it."

    public func fitsWhole(_ lane: SourceMaterialPolicy.Lane) -> Bool {
        locatedText.count <= SourceMaterialPolicy.budget(lane)
    }

    /// `cap` is in characters, in all.
    public func passagesBlock(_ hits: [Hit], cap: Int = 7_000) -> String {
        var lines = ["SOURCE PASSAGES from \"\(data.title)\" (each under its label; the labels are for locating, never"
                     + " read aloud)" + (isCode ? ":" : ". " + Self.formulaRule)]
        var used = lines[0].count
        for hit in hits {
            let label = hit.unit.label + (hit.unit.title.isEmpty || hit.unit.title == hit.unit.label ? ""
                                          : " " + hit.unit.title.prefix(60))
            var text = hit.chunk.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let room = cap - used - label.count - 8
            guard room > 120 else { break }
            if text.count > room { text = String(text.prefix(room)) + "…" }
            let line = "[\(label)] " + text
            lines.append(line)
            used += line.count + 1
        }
        return lines.joined(separator: "\n")
    }

    /// Pass 1, method unit openings, captions and equations, cut at `cap`.
    public func quickMaterial(cap: Int = 12_000) -> String {
        var parts: [String] = []
        if !data.passOne.isEmpty { parts.append(data.passOne) }
        if !data.authors.isEmpty { parts.append("Authors (as the source lists them): " + data.authors.joined(separator: ", ")) }
        if let line = Self.firstPublishedLine(data) { parts.append(line) }
        let method = data.method.compactMap(unit)
        if !method.isEmpty {
            var lines = ["Method, in the source's own order:"]
            for unit in method {
                let text = data.chunks.first { $0.unit == unit.id }?.text ?? unit.caption ?? ""
                lines.append("[\(unit.label) \(unit.title)] " + String(text.prefix(700)))
            }
            parts.append(lines.joined(separator: "\n"))
        }
        let captions = data.units.filter { [.figure, .table, .equation].contains($0.kind) && !data.method.contains($0.id) }
        if !captions.isEmpty {
            parts.append("Figures, tables and equations:\n" + captions.map {
                "[\($0.label)] " + String(($0.caption ?? $0.title).prefix(400))
            }.joined(separator: "\n"))
        }
        let hunks = data.units.filter { $0.kind == .hunk }
        if !hunks.isEmpty {
            parts.append("Hunks of the diff (path:lines):\n" + hunks.prefix(40).map {
                "[\($0.label)] " + $0.title
            }.joined(separator: "\n"))
        }
        if let block = verificationBlock() { parts.append(block) }
        let joined = parts.joined(separator: "\n\n")
        return joined.count > cap ? String(joined.prefix(cap)) + "\n…" : joined
    }

    /// A request for the whole source ("explain this paper"), not about one part.
    public static func asksForOverview(_ text: String) -> Bool {
        let pattern = #"\b(help me understand|explain (this|the|it)|summari[sz]e|walk me through (this|it|the paper|the source)|"#
            + #"what is (this|it) about|tell me about (this|it)|go through (this|it)|what does (this|it) say|read (this|it))\b"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Added lines per file, change apart from tests and fakes. `nil` for a source that is not code.
    public func changeSizeBlock() -> String? {
        guard isCode else { return nil }
        let files = units(of: .file)
        guard !files.isEmpty else { return nil }
        let hunks = units(of: .hunk)
        let rows = files.map { file -> (path: String, added: Int, test: Bool) in
            let path = file.path ?? file.label
            let added = hunks.filter { $0.parent == file.id }.reduce(0) { $0 + ($1.changed?.count ?? 0) }
            return (path, added, DiffPick.isTest(path))
        }
        func line(_ name: String, _ group: [(path: String, added: Int, test: Bool)]) -> String {
            "- \(name): \(group.reduce(0) { $0 + $1.added }) added lines in \(group.count) file(s)"
                + (group.isEmpty ? "" : ": " + group.map { "[\($0.path)] \($0.added)" }.joined(separator: ", "))
        }
        return (["THE SIZE OF THE CHANGE (counted from the diff):",
                 line("code", rows.filter { !$0.test }), line("tests and fakes", rows.filter { $0.test })])
            .joined(separator: "\n")
    }

    public func verificationBlock() -> String? {
        let checked = units(of: .verified)
        let unchecked = units(of: .notVerified)
        guard !checked.isEmpty || !unchecked.isEmpty else { return nil }
        var lines = ["WHAT THE SOURCE SAYS WAS CHECKED:"]
        lines += checked.isEmpty ? ["- nothing"] : checked.map { "- [\($0.label)] \($0.caption ?? $0.title)" }
        lines.append("WHAT THE SOURCE SAYS WAS NOT CHECKED, OR DOES NOT SAY:")
        lines += unchecked.isEmpty ? ["- nothing named"] : unchecked.map { "- [\($0.label)] \($0.caption ?? $0.title)" }
        return lines.joined(separator: "\n")
    }

    // MARK: Checks

    /// C1: claim sentences and how many name a place. Questions, offers and short lines are no claims.
    public func claimCounts(_ text: String) -> (sentences: Int, located: Int, unlocated: Int) {
        let sentences = Self.sentences(text).filter { sentence in
            let trimmed = sentence.trimmingCharacters(in: .whitespaces)
            return !trimmed.hasSuffix("?") && trimmed.split(separator: " ").count >= 6
        }
        let located = sentences.filter { !Self.locators(in: $0).isEmpty || $0.contains("[") || mentionsUnitLabel($0) }
        return (sentences.count, located.count, sentences.count - located.count)
    }

    private func mentionsUnitLabel(_ sentence: String) -> Bool {
        let lower = sentence.lowercased()
        return data.units.contains { unit in
            (unit.kind == .verified || unit.kind == .notVerified || unit.kind == .file || unit.kind == .hunk)
                && (lower.contains(unit.label.lowercased()) || (unit.path.map { lower.contains(($0 as NSString).lastPathComponent.lowercased()) } ?? false))
        } || lower.contains("pr body") || lower.contains("ci check") || lower.contains("the abstract")
            || lower.contains("the conclusion")
    }

    public func badLocators(_ text: String) -> [String] {
        Self.locators(in: text).filter { resolve($0) == nil }.map(\.description)
    }

    /// C3: locator numbers and small counts (under 10, no decimal) are skipped.
    public func numbersNotInCited(_ text: String, hits: [Hit]) -> [String] {
        let cited = hits.map { $0.chunk.text + " " + ($0.unit.caption ?? "") }.joined(separator: " ")
        let locatorNumbers = Set(Self.locators(in: text).map(\.value))
        guard let regex = try? NSRegularExpression(pattern: #"\d+(?:\.\d+)?%?"#) else { return [] }
        let normal = Self.normalised(text)
        var missing: [String] = []
        for match in regex.matches(in: normal, range: NSRange(normal.startIndex..., in: normal)) {
            guard let range = Range(match.range, in: normal) else { continue }
            let number = String(normal[range]).trimmingCharacters(in: CharacterSet(charactersIn: "%"))
            if locatorNumbers.contains(number) { continue }
            if !number.contains("."), (Int(number) ?? 0) < 10 { continue }
            if !cited.contains(number), !missing.contains(number) { missing.append(number) }
        }
        return missing
    }

    /// C4: captions with no number, no place, and none of the source's own terms.
    public func genericCaptions(_ captions: [String]) -> [String] {
        let terms = sourceTerms
        return captions.filter { caption in
            if caption.contains(where: \.isNumber) { return false }
            if !Self.locators(in: caption).isEmpty { return false }
            let words = BM25Index.tokens(caption)
            return !words.contains { terms.contains($0) }
        }
    }

    private var sourceTerms: Set<String> {
        var terms = Set<String>()
        for unit in data.units where unit.kind != .verified && unit.kind != .notVerified {
            for word in BM25Index.tokens(unit.title) where word.count >= 4 { terms.insert(word) }
        }
        let pattern = #"\b(?:[A-Z][a-z]+[A-Z]\w*|[A-Z]{2,}\w*|\w+_\w+|\w*\d\w*[A-Za-z]\w*)\b"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for chunk in data.chunks.prefix(400) {
                let text = chunk.text
                for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                    if let range = Range(match.range, in: text) { terms.insert(text[range].lowercased()) }
                }
            }
        }
        return terms.subtracting(BM25Index.stopwords)
    }

    static func firstPublishedLine(_ data: SourceRecordData) -> String? {
        guard let date = data.date, !date.isEmpty else { return nil }
        return "First published: \(date). The year on the island is this year, never a revision date."
    }

    public var firstPublishedYear: Int? {
        data.date.flatMap { Int($0.prefix(4)) }.flatMap { (1900...2100).contains($0) ? $0 : nil }
    }

    /// The header with its year set to first publication. `nil` when no repair is needed;
    /// a year inside the title stays.
    public func headerYearRepair(_ document: String) -> (header: String, was: String, now: String, basis: String)? {
        guard let year = firstPublishedYear,
              let line = document.components(separatedBy: "\n").first(where: {
                  OpenUILang.statementID(of: $0) == "header" && $0.contains("CardHeader(")
              }),
              let regex = try? NSRegularExpression(pattern: #"\b(?:19|20)\d{2}\b"#) else { return nil }
        let inTitle = Set(regex.matches(in: data.title, range: NSRange(data.title.startIndex..., in: data.title))
            .compactMap { Range($0.range, in: data.title).map { String(data.title[$0]) } })
        var wrong: String?
        var fixed = line
        for match in regex.matches(in: line, range: NSRange(line.startIndex..., in: line)).reversed() {
            guard let range = Range(match.range, in: line) else { continue }
            let found = String(line[range])
            guard found != String(year), !inTitle.contains(found) else { continue }
            wrong = found
            if let target = Range(match.range, in: fixed) { fixed.replaceSubrange(target, with: String(year)) }
        }
        guard let wrong else { return nil }
        return (fixed, wrong, String(year), data.ref.lowercased().contains("arxiv") ? "arxiv_v1" : "submitted_v1")
    }

    public static func replacingHeader(in document: String, with header: String) -> String {
        document.components(separatedBy: "\n")
            .map { OpenUILang.statementID(of: $0) == "header" && $0.contains("CardHeader(") ? header : $0 }
            .joined(separator: "\n")
    }

    /// C5: a header naming people the source does not list mismatches.
    public func headerMismatch(_ header: String) -> String? {
        guard !data.authors.isEmpty else { return nil }
        let known = data.authors.map { $0.lowercased() }
        guard let regex = try? NSRegularExpression(pattern: #"\b([A-Z][a-z]+)\s+([A-Z][a-z]+)\b"#) else { return nil }
        let titleWords = Set(BM25Index.tokens(data.title))
        var invented: [String] = []
        for match in regex.matches(in: header, range: NSRange(header.startIndex..., in: header)) {
            guard let first = Range(match.range(at: 1), in: header), let last = Range(match.range(at: 2), in: header)
            else { continue }
            let given = header[first].lowercased()
            let family = header[last].lowercased()
            if titleWords.contains(given) || titleWords.contains(family) { continue }
            if BM25Index.stopwords.contains(given) { continue }
            if !known.contains(where: { $0.contains(given) && $0.contains(family) }) {
                invented.append(header[first] + " " + header[last])
            }
        }
        return invented.isEmpty ? nil : "names not in the source: " + invented.prefix(3).joined(separator: ", ")
    }

    public static func sentences(_ text: String) -> [String] {
        var found: [String] = []
        #if os(WASI)
        // corelibs Foundation has no sentence enumeration: split after .!? (and closers) plus whitespace.
        var current = ""
        var pendingEnd = false
        func flush() {
            let sentence = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty { found.append(sentence) }
            current = ""
            pendingEnd = false
        }
        for character in text {
            if character.isNewline {
                flush()
                continue
            }
            if pendingEnd, character.isWhitespace {
                flush()
                continue
            }
            current.append(character)
            if ".!?…".contains(character) {
                pendingEnd = true
            } else if pendingEnd, !"\"'”’)]".contains(character) {
                pendingEnd = false
            }
        }
        flush()
        #else
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .localized]) { sub, _, _, _ in
            if let sub, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                found.append(sub.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        #endif
        return found
    }

    // MARK: Chunking

    /// Cuts at paragraph or sentence ends.
    public static func chunk(_ text: String, unit: String, offset: Int, size: Int = 800) -> [SourceChunk] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        var chunks: [SourceChunk] = []
        var current = ""
        var start = offset
        var position = offset
        for paragraph in trimmed.components(separatedBy: "\n") {
            let piece = paragraph.trimmingCharacters(in: .whitespaces)
            defer { position += paragraph.count + 1 }
            guard !piece.isEmpty else { continue }
            if current.count + piece.count > size, !current.isEmpty {
                chunks.append(SourceChunk(unit: unit, text: current, offset: start))
                current = ""
                start = position
            }
            if piece.count > size * 2 {
                var part = ""
                for sentence in sentences(piece) {
                    if part.count + sentence.count > size, !part.isEmpty {
                        chunks.append(SourceChunk(unit: unit, text: (current.isEmpty ? "" : current + "\n") + part,
                                                  offset: start))
                        current = ""
                        part = ""
                        start = position
                    }
                    part += (part.isEmpty ? "" : " ") + sentence
                }
                current += (current.isEmpty ? "" : "\n") + part
            } else {
                current += (current.isEmpty ? "" : "\n") + piece
            }
        }
        if !current.isEmpty { chunks.append(SourceChunk(unit: unit, text: current, offset: start)) }
        return chunks
    }
}

/// Every call reads a held source the same way: whole when it fits the lane budget, else relevant units with
/// neighbours and a left-out line. `CANVAS_SOURCE_BUDGET_<LANE>` (characters) overrides a budget.
public enum SourceMaterialPolicy {
    public enum Lane: String, Sendable, CaseIterable {
        case voice
        case author
        case deepRead = "deep_read"
        /// Reads only matching units: given the whole paper it drew the paper, not the idea asked about.
        case walk
    }

    static let defaults: [Lane: Int] = [.voice: 60_000, .author: 60_000, .deepRead: 60_000, .walk: 10_000]

    public static func budget(_ lane: Lane) -> Int {
        let key = "CANVAS_SOURCE_BUDGET_" + lane.rawValue.uppercased()
        if let value = ProcessInfo.processInfo.environment[key].flatMap(Int.init), value > 0 { return value }
        return defaults[lane] ?? 60_000
    }
}

public struct SourceMaterial: Sendable, Equatable {
    public var text: String
    public var complete: Bool
    /// In reading order.
    public var units: [String]
    public var leftOut: [String]
    public var budget: Int

    public init(text: String, complete: Bool, units: [String], leftOut: [String], budget: Int) {
        self.text = text
        self.complete = complete
        self.units = units
        self.leftOut = leftOut
        self.budget = budget
    }

    public var traceLine: String {
        "complete=\(complete ? "yes" : "no") chars=\(text.count) units=\(units.count) left_out=\(leftOut.count)"
            + " budget=\(budget)"
    }
}

/// Removes only bracketed markers whose text is a label of the held source ("[§3.3]", "[Fig. 5]").
/// Any other bracket stays.
public enum CitationMarkers {
    public static func strip(_ text: String, labels: [String]) -> String {
        guard text.contains("["), !labels.isEmpty,
              let regex = try? NSRegularExpression(pattern: #"\s*\[([^\[\]]{1,120})\]"#) else { return text }
        let known = labels.map { $0.lowercased() }.filter { !$0.isEmpty }
        var out = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let inner = Range(match.range(at: 1), in: text), let whole = Range(match.range, in: out) else { continue }
            let pieces = text[inner].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            let recognised = !pieces.isEmpty && pieces.allSatisfy { piece in
                known.contains { piece == $0 || piece.hasPrefix($0 + " ") }
            }
            if recognised { out.replaceSubrange(whole, with: "") }
        }
        return out
    }
}

/// Ranks a few hundred chunks (a 400k-character source) in well under 10 ms.
struct BM25Index: Sendable {
    private let postings: [String: [(doc: Int, tf: Int)]]
    private let lengths: [Int]
    private let average: Double

    static let stopwords: Set<String> = [
        "the", "a", "an", "and", "or", "of", "to", "in", "on", "for", "is", "are", "was", "were", "be", "been", "it",
        "its", "this", "that", "these", "those", "with", "as", "by", "at", "from", "what", "how", "why", "which",
        "who", "does", "do", "did", "can", "could", "would", "should", "will", "i", "you", "we", "they", "he", "she",
        "me", "my", "our", "your", "their", "about", "into", "than", "then", "so", "if", "but", "not", "no", "yes",
        "there", "here", "when", "where", "also", "just", "like", "use", "used", "using", "one", "two", "paper",
        "tell", "show", "explain", "mean", "means", "say", "says", "said", "part", "thing", "things", "get", "got",
        "have", "has", "had", "all", "any", "some", "more", "most", "very", "much", "many", "each", "other", "such",
    ]

    static func tokens(_ text: String) -> [String] {
        text.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") })
            .map(String.init).filter { $0.count >= 2 && !stopwords.contains($0) }
    }

    init(_ texts: [String]) {
        var postings: [String: [(doc: Int, tf: Int)]] = [:]
        var lengths: [Int] = []
        for (doc, text) in texts.enumerated() {
            let words = Self.tokens(text)
            lengths.append(words.count)
            var counts: [String: Int] = [:]
            for word in words { counts[word, default: 0] += 1 }
            for (word, tf) in counts { postings[word, default: []].append((doc, tf)) }
        }
        self.postings = postings
        self.lengths = lengths
        self.average = lengths.isEmpty ? 1 : max(1, Double(lengths.reduce(0, +)) / Double(lengths.count))
    }

    func rank(_ query: String, k1: Double = 1.2, b: Double = 0.75) -> [Int: Double] {
        let count = Double(lengths.count)
        var scores: [Int: Double] = [:]
        for word in Set(Self.tokens(query)) {
            guard let list = postings[word] else { continue }
            let idf = log(1 + (count - Double(list.count) + 0.5) / (Double(list.count) + 0.5))
            for (doc, tf) in list {
                let length = Double(lengths[doc])
                let weight = Double(tf) * (k1 + 1) / (Double(tf) + k1 * (1 - b + b * length / average))
                scores[doc, default: 0] += idf * weight
            }
        }
        return scores
    }
}

/// Newest wins; saved as `record.json` beside the board's saved text.
public final class SourceRecordStore: Sendable {
    public static let shared = SourceRecordStore()

    private struct State {
        var records: [UUID: SourceRecord] = [:]
        var loaded: Set<UUID> = []
        /// By PR short name, noted before or after its record is built.
        var checks: [String: (passed: Int, failed: Int, pending: Int)] = [:]
        var failedChecks: [String: [String]] = [:]
    }

    private let state = Mutex(State())

    public init() {}

    private func file(board: UUID) -> URL? {
        DocumentSourceStore.shared.folder(board: board)?.appendingPathComponent("record.json")
    }

    public func set(_ record: SourceRecord, board: UUID) {
        state.withLock {
            $0.records[board] = record
            $0.loaded.insert(board)
        }
        guard let file = file(board: board), let data = try? JSONEncoder().encode(record.data) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomicWhereSupported)
    }

    public func record(board: UUID) -> SourceRecord? {
        if let held = state.withLock({ $0.loaded.contains(board) ? Optional($0.records[board]) : nil }) { return held }
        var loaded: SourceRecord?
        if let file = file(board: board), let data = try? Data(contentsOf: file),
           let decoded = try? JSONDecoder().decode(SourceRecordData.self, from: data) {
            loaded = SourceRecord(decoded)
        }
        return state.withLock { held in
            if !held.loaded.contains(board) {
                held.loaded.insert(board)
                held.records[board] = loaded
            }
            return held.records[board]
        }
    }

    public func remove(board: UUID) {
        state.withLock {
            $0.records[board] = nil
            $0.loaded.insert(board)
        }
    }

    public func noteChecks(pr shortName: String, passed: Int, failed: Int, pending: Int) {
        state.withLock { $0.checks[shortName] = (passed, failed, pending) }
    }

    public func checks(pr shortName: String) -> (passed: Int, failed: Int, pending: Int)? {
        state.withLock { $0.checks[shortName] }
    }

    public func noteFailedChecks(pr shortName: String, names: [String]) {
        state.withLock { $0.failedChecks[shortName] = names }
    }

    public func failedChecks(pr shortName: String) -> [String] {
        state.withLock { $0.failedChecks[shortName] ?? [] }
    }
}

/// Staging calls it for every plan version that carries a source unit; each unit runs once.
public final class SourceTurnHook: Sendable {
    public static let shared = SourceTurnHook()
    public typealias Handler = @Sendable (UUID, Decide.TurnPlan) async -> Void
    private let handler = Mutex<Handler?>(nil)

    public init() {}

    public func set(_ handler: @escaping Handler) {
        self.handler.withLock { $0 = handler }
    }

    /// Whether a host installed its handler; a second host in the same process keeps the first one's.
    public var isSet: Bool { handler.withLock { $0 != nil } }

    public func staged(_ plan: Decide.TurnPlan, board: UUID?) async {
        guard let board, plan.showsSourceUnit != nil || plan.sourceAnswer?.section != nil,
              let handler = handler.withLock({ $0 }) else { return }
        await handler(board, plan)
    }
}

extension SourceRecord {
    /// C4 and C5. When the header names people the source does not list, returns it rewritten.
    public func islandCheck(_ document: String) -> (generic: [String], header: String?, repairedHeader: String?) {
        let lines = document.split(separator: "\n").map(String.init)
        var captions: [String] = []
        for line in lines where line.contains("= Frame(") {
            guard let open = line.range(of: "Frame(\""), let close = line[open.upperBound...].range(of: "\"") else { continue }
            captions.append(String(line[open.upperBound..<close.lowerBound]))
        }
        let generic = genericCaptions(captions)
        guard let header = lines.first(where: { OpenUILang.statementID(of: $0) == "header" && $0.contains("CardHeader(") }),
              let mismatch = headerMismatch(header) else { return (generic, nil, nil) }
        let names = data.authors.prefix(3).joined(separator: ", ") + (data.authors.count > 3 ? " et al." : "")
        let repaired = OpenUILang.statement("header", "CardHeader(\(OpenUILang.string(data.title)), \(OpenUILang.string(names)))")
        return (generic, mismatch, repaired)
    }
}

extension SourceRecord: Codable {
    public convenience init(from decoder: Decoder) throws { self.init(try SourceRecordData(from: decoder)) }
    public func encode(to encoder: Encoder) throws { try data.encode(to: encoder) }
}
