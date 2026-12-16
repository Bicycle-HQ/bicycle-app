import Foundation

// Pure: no git, no processes; only the PR head's files are read, for call lines. In Base so the web lays out a supplied PR's map.

public struct DiffFile: Sendable, Equatable {
    /// The new path; nil for a deleted file.
    public var path: String?
    /// The old path; nil for an added file.
    public var oldPath: String?
    public var hunks: [DiffHunk]
    public var shownPath: String { path ?? oldPath ?? "" }

    public init(path: String?, oldPath: String?, hunks: [DiffHunk]) {
        self.path = path
        self.oldPath = oldPath
        self.hunks = hunks
    }
}

public struct DiffHunk: Sendable, Equatable {
    public var newStart: Int
    public var newEnd: Int
    public var text: String
    public var added: Set<Int>
    /// Added lines, and where removed lines were.
    public var touched: [Int]

    public init(newStart: Int, newEnd: Int, text: String, added: Set<Int>, touched: [Int]) {
        self.newStart = newStart
        self.newEnd = newEnd
        self.text = text
        self.added = added
        self.touched = touched
    }
}

public enum ChangeMapLayout {

    // MARK: - Diff

    public static func parseDiff(_ diff: String) -> [DiffFile] {
        var files: [DiffFile] = []
        var oldPath: String?
        var lines: [String] = []
        var hunk: DiffHunk?
        var next = 0
        func closeHunk() {
            guard var open = hunk, !files.isEmpty else { return }
            while lines.last == "" { lines.removeLast() }
            open.text = lines.joined(separator: "\n")
            open.newEnd = max(open.newStart, next - 1)
            files[files.count - 1].hunks.append(open)
            hunk = nil
            lines = []
        }
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("diff --git ") {
                closeHunk()
                oldPath = nil
                continue
            }
            // Inside a hunk a removed "-- comment" line also starts with "--- ".
            if hunk == nil, line.hasPrefix("--- ") { oldPath = diffPath(line); continue }
            if hunk == nil, line.hasPrefix("+++ ") {
                files.append(DiffFile(path: diffPath(line), oldPath: oldPath, hunks: []))
                continue
            }
            if line.hasPrefix("@@"), let header = hunkHeader(line) {
                closeHunk()
                hunk = DiffHunk(newStart: header, newEnd: header, text: "", added: [], touched: [])
                next = header
                lines = [line]
                continue
            }
            guard hunk != nil, let first = line.first else { continue }
            switch first {
            case " ": next += 1
            case "+": hunk?.added.insert(next); hunk?.touched.append(next); next += 1
            case "-": hunk?.touched.append(next)
            case "\\": break
            default: continue
            }
            lines.append(line)
        }
        closeHunk()
        return files.filter { !$0.hunks.isEmpty }
    }

    private static func diffPath(_ line: String) -> String? {
        var path = String(line.dropFirst(4))
        if let tab = path.firstIndex(of: "\t") { path = String(path[..<tab]) }
        if path.hasPrefix("\""), path.hasSuffix("\""), path.count >= 2 { path = String(path.dropFirst().dropLast()) }
        if path == "/dev/null" { return nil }
        if path.hasPrefix("a/") || path.hasPrefix("b/") { path.removeFirst(2) }
        return path
    }

    private static func hunkHeader(_ line: String) -> Int? {
        guard let plus = line.range(of: " +") else { return nil }
        let digits = line[plus.upperBound...].prefix { $0.isNumber }
        return Int(digits)
    }

    // MARK: - Cards

    struct Draft {
        var function: String
        var symbol: String?
        var path: String
        var changed: Bool
        var hunk: DiffHunk?
        var line: Int
        var isTest: Bool
        var id = ""
    }

    struct Edge {
        var from: Int
        var to: Int
        var label: String
        var confidence: Double
        var callLine: Int
    }

    public struct Layout: Sendable {
        public var cards: [ChangeMapCard]
        public var document: String
    }

    public static func layout(prName: String, title: String, files: [DiffFile], graph: CallGraph,
                       worktree: String) -> Layout {
        let sources = SourceLines(root: worktree)
        var symbolsByFile: [String: [GraphSymbol]] = [:]
        for symbol in graph.symbols.values { symbolsByFile[symbol.path, default: []].append(symbol) }

        var drafts: [Draft] = []
        for file in files {
            let path = file.shownPath
            let test = isTest(path)
            for hunk in file.hunks {
                let touched = hunk.touched.isEmpty ? [hunk.newStart] : hunk.touched
                let low = touched.min() ?? hunk.newStart, high = touched.max() ?? hunk.newStart
                // The innermost symbol around the first change, else the innermost it overlaps; ties go to the earlier line.
                func innermost(_ symbols: [GraphSymbol]) -> GraphSymbol? {
                    symbols.min {
                        ($0.endLine - $0.startLine, $0.startLine, $0.name) < ($1.endLine - $1.startLine, $1.startLine, $1.name)
                    }
                }
                let overlapping = file.path == nil ? [] : (symbolsByFile[path] ?? [])
                    .filter { $0.startLine <= high && $0.endLine >= low }
                let around = innermost(overlapping.filter { $0.startLine <= low && $0.endLine >= low })
                    ?? innermost(overlapping)
                let name = around?.name
                    ?? (test ? testName(sources.lines(path), hunk: hunk) : nil)
                    ?? (path as NSString).lastPathComponent
                drafts.append(Draft(function: name, symbol: around?.id, path: path, changed: true,
                                    hunk: hunk, line: file.path == nil ? 0 : hunk.newStart, isTest: test))
            }
        }

        var callees: [String: [String: Double]] = [:]
        for call in graph.calls where call.from != call.to {
            callees[call.from, default: [:]][call.to] = max(callees[call.from]?[call.to] ?? 0, call.confidence)
        }

        // Unchanged functions that connect two changed ones.
        let changed = Set(drafts.compactMap(\.symbol))
        var connectors: [String] = []
        for draft in drafts {
            guard let from = draft.symbol else { continue }
            for middle in (callees[from] ?? [:]).keys.sorted() where !changed.contains(middle) {
                guard graph.symbols[middle] != nil, !connectors.contains(middle),
                      (callees[middle] ?? [:]).keys.contains(where: { changed.contains($0) && $0 != from })
                else { continue }
                connectors.append(middle)
            }
        }
        for id in connectors {
            guard let symbol = graph.symbols[id] else { continue }
            drafts.append(Draft(function: symbol.name, symbol: id, path: symbol.path, changed: false,
                                hunk: nil, line: symbol.startLine, isTest: isTest(symbol.path)))
        }
        let onMap = changed.union(connectors)
        func firstCard(_ symbol: String) -> Int? { drafts.firstIndex { $0.symbol == symbol } }

        var edges: [Edge] = []
        func add(_ edge: Edge) {
            guard edge.from != edge.to, !edges.contains(where: { $0.from == edge.from && $0.to == edge.to }) else { return }
            edges.append(edge)
        }
        // Once per symbol, from the card whose hunk holds the call.
        var done: Set<String> = []
        for draft in drafts {
            guard let from = draft.symbol, done.insert(from).inserted, let symbol = graph.symbols[from] else { continue }
            let mine = drafts.indices.filter { drafts[$0].symbol == from }
            for (to, confidence) in (callees[from] ?? [:]).sorted(by: { $0.key < $1.key }) where onMap.contains(to) {
                // A connector's calls only matter where they reach a change.
                if !draft.changed, !changed.contains(to) { continue }
                guard let target = firstCard(to), let callee = graph.symbols[to] else { continue }
                let line = callLine(sources.lines(symbol.path), name: callee.name,
                                    from: symbol.startLine, to: symbol.endLine)
                let source = mine.first { index in
                    guard let hunk = drafts[index].hunk else { return false }
                    return line >= hunk.newStart && line <= hunk.newEnd
                } ?? mine[0]
                let added = drafts[source].hunk?.added.contains(line) ?? false
                add(Edge(from: source, to: target, label: added ? "added call" : "calls \(callee.name)()",
                         confidence: confidence, callLine: line))
            }
        }
        // A test hunk with no function around it: the file's top-level calls, kept when the hunk names the callee.
        for (index, draft) in drafts.enumerated() where draft.symbol == nil && draft.isTest {
            guard let hunk = draft.hunk else { continue }
            var reached: [String: Double] = callees.first { $0.key.hasSuffix(":file:\(draft.path)") }?.value ?? [:]
            for symbol in symbolsByFile[draft.path] ?? [] {
                for (to, confidence) in callees[symbol.id] ?? [:] { reached[to] = max(reached[to] ?? 0, confidence) }
            }
            for (to, confidence) in reached.sorted(by: { $0.key < $1.key }) where onMap.contains(to) {
                guard let target = firstCard(to), let callee = graph.symbols[to] else { continue }
                let line = callLine(sources.lines(draft.path), name: callee.name, from: hunk.newStart, to: hunk.newEnd)
                guard line > 0 else { continue }
                add(Edge(from: index, to: target, label: hunk.added.contains(line) ? "added call" : "calls \(callee.name)()",
                         confidence: confidence, callLine: line))
            }
        }
        for (index, draft) in drafts.enumerated() where draft.changed {
            guard let symbol = draft.symbol,
                  let next = drafts.indices.first(where: { $0 > index && drafts[$0].symbol == symbol && drafts[$0].changed })
            else { continue }
            add(Edge(from: index, to: next, label: "same function, next change", confidence: 1, callLine: 0))
        }

        let order = walkOrder(drafts, edges)
        for (step, index) in order.enumerated() { drafts[index].id = "c\(step + 1)" }
        let cards = order.map { index in
            let draft = drafts[index]
            return ChangeMapCard(id: draft.id, function: draft.function, path: draft.path, changed: draft.changed,
                                 hunk: draft.hunk?.text ?? "", line: draft.line)
        }
        return Layout(cards: cards, document: document(prName: prName, title: title, order: order,
                                                       drafts: drafts, edges: edges))
    }

    /// The main function first (changed, non-test, uncalled by changed code, most changed callees), then depth first, then the rest by file, tests last.
    static func walkOrder(_ drafts: [Draft], _ edges: [Edge]) -> [Int] {
        var outgoing: [Int: [Int]] = [:], incoming: [Int: [Int]] = [:]
        for edge in edges {
            outgoing[edge.from, default: []].append(edge.to)
            incoming[edge.to, default: []].append(edge.from)
        }
        // Changed cards one call away, looking through unchanged ones.
        func changedNear(_ start: Int, _ adjacency: [Int: [Int]]) -> [Int] {
            var found: [Int] = [], seen: Set<Int> = [start], stack = adjacency[start] ?? []
            while let next = stack.popLast() {
                guard seen.insert(next).inserted else { continue }
                if drafts[next].changed { found.append(next) } else { stack += adjacency[next] ?? [] }
            }
            return found
        }
        let candidates = drafts.indices.filter { index in
            drafts[index].changed && !drafts[index].isTest
                && !changedNear(index, incoming).contains { !drafts[$0].isTest }
        }
        var best: Int?
        for index in candidates where best == nil
            || changedNear(index, outgoing).count > changedNear(best!, outgoing).count {
            best = index
        }
        let main = best ?? drafts.indices.first { !drafts[$0].isTest } ?? 0

        var order: [Int] = [], seen: Set<Int> = []
        func visit(_ index: Int) {
            guard !drafts[index].isTest, seen.insert(index).inserted else { return }
            order.append(index)
            for next in outgoing[index] ?? [] { visit(next) }
        }
        if !drafts.isEmpty { visit(main) }
        var files: [String] = drafts.isEmpty ? [] : [drafts[main].path]
        for draft in drafts where !files.contains(draft.path) { files.append(draft.path) }
        for file in files {
            for index in drafts.indices where drafts[index].path == file { visit(index) }
        }
        for index in drafts.indices where drafts[index].isTest && seen.insert(index).inserted { order.append(index) }
        return order
    }

    // MARK: - Document

    static func document(prName: String, title: String, order: [Int], drafts: [Draft], edges: [Edge]) -> String {
        var groups: [String] = []
        for index in order where !groups.contains(drafts[index].path) { groups.append(drafts[index].path) }
        let groupIDs = groups.indices.map { "g\($0 + 1)" }
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        let sortedEdges = edges.sorted { (position[$0.from] ?? 0, position[$0.to] ?? 0) < (position[$1.from] ?? 0, position[$1.to] ?? 0) }
        let edgeIDs = sortedEdges.indices.map { "e\($0 + 1)" }
        let q = OpenUILang.string
        var lines = [OpenUILang.statement("root",
            "ChangeMap(\(q(prName)), \(q(title)), \(OpenUILang.list(groupIDs)), \(OpenUILang.list(edgeIDs)), false)")]
        for (id, path) in zip(groupIDs, groups) {
            let cards = order.filter { drafts[$0].path == path }.map { drafts[$0].id }
            lines.append(OpenUILang.statement(id, "ChangeGroup(\(q(path)), \(OpenUILang.list(cards)), true)"))
        }
        for index in order {
            let card = drafts[index]
            lines.append(OpenUILang.statement(card.id,
                "ChangeCard(\(q(card.function)), \(q(card.changed ? "changed" : "unchanged")), \(q(card.path)), "
                + "\(q(card.hunk?.text ?? "")), \(card.line))"))
        }
        for (id, edge) in zip(edgeIDs, sortedEdges) {
            lines.append(OpenUILang.statement(id,
                "ChangeEdge(\(q(drafts[edge.from].id)), \(q(drafts[edge.to].id)), \(q(edge.label)), "
                + "\(confidenceText(edge.confidence)), \(edge.callLine))"))
        }
        return lines.joined(separator: "\n")
    }

    static func confidenceText(_ value: Double) -> String {
        var text = String(format: "%.2f", min(1, max(0, value)))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }

    /// The partial flag is the root's last argument.
    public static func markingPartial(_ document: String) -> String {
        let end = document.firstIndex(of: "\n") ?? document.endIndex
        let root = document[..<end]
        guard root.hasSuffix(", false)") else { return document }
        return root.dropLast(", false)".count) + ", true)" + document[end...]
    }

    // MARK: - Reading the head's files

    /// The first line in `from...to` that calls `name`, or 0.
    static func callLine(_ lines: [Substring], name: String, from: Int, to: Int) -> Int {
        guard from >= 1, from <= to, !lines.isEmpty,
              let pattern = try? NSRegularExpression(pattern: #"(?<![\w$])"#
                  + NSRegularExpression.escapedPattern(for: name) + #"\s*(?:<[^>\n]*>)?\s*\("#)
        else { return 0 }
        for number in from...min(to, lines.count) {
            let line = String(lines[number - 1])
            if pattern.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil { return number }
        }
        return 0
    }

    private static let testCall = try? NSRegularExpression(
        pattern: #"^\s*(test|it|describe|context|beforeEach|afterEach|beforeAll|afterAll)(?:\.\w+)?\(\s*(?:(['"`])(.*?)\2)?"#)

    /// A test the hunk adds, else the nearest test block above its first change.
    static func testName(_ lines: [Substring], hunk: DiffHunk) -> String? {
        guard let testCall, !lines.isEmpty else { return nil }
        func block(at number: Int) -> (title: String?, keyword: String)? {
            guard number >= 1, number <= lines.count else { return nil }
            let line = String(lines[number - 1])
            guard let match = testCall.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                  let keyword = Range(match.range(at: 1), in: line)
            else { return nil }
            let title = Range(match.range(at: 3), in: line).map { String(line[$0]) }
            return (title?.isEmpty == false ? title : nil, String(line[keyword]))
        }
        for number in hunk.added.sorted() {
            if let title = block(at: number)?.title { return title }
        }
        let first = hunk.touched.first ?? hunk.newStart
        for number in stride(from: min(first, lines.count), through: 1, by: -1) {
            if let found = block(at: number) { return found.title ?? found.keyword }
        }
        return nil
    }

    static func isTest(_ path: String) -> Bool {
        let lower = path.lowercased()
        let file = (lower as NSString).lastPathComponent
        if lower.hasPrefix("test/") || lower.hasPrefix("tests/") || lower.contains("/test/") || lower.contains("/tests/")
            || lower.contains("__tests__/") || lower.contains("/spec/") { return true }
        return file.contains(".test.") || file.contains(".spec.") || file.contains("_test.") || file.contains("_spec.")
            || file.hasPrefix("test_") || file.hasSuffix("tests.swift") || file.hasSuffix("test.swift")
            || file.hasSuffix("test.java") || file.hasSuffix("test.kt")
    }
}

private final class SourceLines {
    private let root: String
    private var cache: [String: [Substring]] = [:]

    init(root: String) { self.root = root }

    func lines(_ path: String) -> [Substring] {
        if let hit = cache[path] { return hit }
        let text = (try? String(contentsOfFile: root + "/" + path, encoding: .utf8)) ?? ""
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        cache[path] = lines
        return lines
    }
}
