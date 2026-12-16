import Foundation

/// The PR hunks the paste plan and code-change author read, within a budget. Files rank by changed lines, changed
/// functions and whether the PR text names them; tests and generated files go last.
public struct DiffPick: Sendable, Equatable {
    public struct File: Sendable, Equatable {
        public var path: String
        /// Lines before the first `@@`.
        public var header: String
        /// Each from its `@@` line.
        public var hunks: [String]
        /// `+` and `-` lines in all hunks.
        public var changedLines: Int
    }

    /// Files in rank order.
    public var text: String
    /// With `hunk_ref: <file>#<n>` above each hunk, so the plan names hunks by ref and never copies them.
    public var labelled: String = ""
    /// Files that kept at least one hunk.
    public var files: Int
    public var totalFiles: Int
    /// Most important first, for the plan prompt.
    public var ranking: [(path: String, lines: Int, functions: Int, named: Bool)]

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.text == rhs.text && lhs.files == rhs.files && lhs.totalFiles == rhs.totalFiles
            && lhs.ranking.map(\.path) == rhs.ranking.map(\.path)
    }

    public var traceLine: String {
        "presentation-skills: diff pick files=\(files)/\(totalFiles) chars=\(text.count)"
    }

    /// `cards` from the stage A map; `prose` is the PR's title, description and comments.
    public static func pick(diff: String, cards: [ChangeMapCard], prose: String, budget: Int) -> DiffPick {
        let files = parse(diff)
        let functions = Dictionary(grouping: cards.filter(\.changed), by: \.path).mapValues(\.count)
        let lowered = prose.lowercased()
        func named(_ path: String) -> Bool {
            let name = (path as NSString).lastPathComponent.lowercased()
            return lowered.contains(path.lowercased()) || (name.count > 3 && lowered.contains(name))
        }
        let scored = files.enumerated().map { index, file -> (file: File, last: Bool, score: Double, index: Int, named: Bool) in
            let isNamed = named(file.path)
            let score = log2(1 + Double(file.changedLines)) + 1.5 * Double(functions[file.path] ?? 0)
                + (isNamed ? 4 : 0)
            return (file, isTest(file.path) || isGenerated(file.path), score, index, isNamed)
        }
        let ranked = scored.sorted { a, b in
            if a.last != b.last { return !a.last }
            if a.score != b.score { return a.score > b.score }
            return a.index < b.index
        }
        // At most a quarter of the budget per file, so the top files all get a place.
        let perFile = max(budget / 4, 4_000)
        var used = 0
        var kept: [String] = []
        var labelled: [String] = []
        var keptFiles = 0
        for entry in ranked {
            let header = entry.file.header.hasSuffix("\n") ? entry.file.header : entry.file.header + "\n"
            var part = ""
            var labelledPart = ""
            for (index, hunk) in entry.file.hunks.enumerated() {
                let piece = hunk.hasSuffix("\n") ? hunk : hunk + "\n"
                let size = (part.isEmpty ? header.count : 0) + piece.count
                guard used + size <= budget, part.count + size <= perFile else { continue }
                labelledPart += (part.isEmpty ? header : "") + "hunk_ref: \(entry.file.path)#\(index + 1)\n" + piece
                part += (part.isEmpty ? header : "") + piece
                used += size
            }
            if !part.isEmpty {
                kept.append(part)
                labelled.append(labelledPart)
                keptFiles += 1
            }
        }
        return DiffPick(text: kept.joined(), labelled: labelled.joined(), files: keptFiles, totalFiles: files.count,
                        ranking: ranked.map { ($0.file.path, $0.file.changedLines, functions[$0.file.path] ?? 0, $0.named) })
    }

    /// `ref` is `<file>#<n>`, n from 1.
    public static func hunk(ref: String, in files: [File]) -> String? {
        guard let mark = ref.lastIndex(of: "#"), let n = Int(ref[ref.index(after: mark)...]), n >= 1 else { return nil }
        let path = String(ref[..<mark]).trimmingCharacters(in: .whitespaces)
        guard let file = files.first(where: { $0.path == path }), n <= file.hunks.count else { return nil }
        return file.hunks[n - 1]
    }

    /// Needs `diff --git` headers.
    public static func parse(_ diff: String) -> [File] {
        var files: [File] = []
        var current: File?
        var hunk: [Substring] = []
        func closeHunk() {
            guard !hunk.isEmpty else { return }
            current?.hunks.append(hunk.joined(separator: "\n"))
            hunk = []
        }
        func closeFile() {
            closeHunk()
            if let file = current { files.append(file) }
            current = nil
        }
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") {
                closeFile()
                let path = line.range(of: " b/").map { String(line[$0.upperBound...]) } ?? String(line.dropFirst(11))
                current = File(path: path, header: String(line), hunks: [], changedLines: 0)
                continue
            }
            guard current != nil else { continue }
            if line.hasPrefix("@@") {
                closeHunk()
                hunk = [line]
            } else if !hunk.isEmpty {
                hunk.append(line)
                if line.hasPrefix("+") || line.hasPrefix("-") { current?.changedLines += 1 }
            } else {
                if line.hasPrefix("+++ b/") { current?.path = String(line.dropFirst(6)) }
                current?.header += "\n" + line
            }
        }
        closeFile()
        return files
    }

    public static func isTest(_ path: String) -> Bool {
        let lowered = path.lowercased()
        let name = (lowered as NSString).lastPathComponent
        let folders = lowered.split(separator: "/").dropLast().map(String.init)
        if folders.contains(where: { ["test", "tests", "spec", "specs", "__tests__", "testsupport", "fixtures", "eval", "evals"].contains($0) }) {
            return true
        }
        return name.contains("test.") || name.contains("tests.") || name.contains(".spec.") || name.hasPrefix("test_")
            || name.contains("_test.")
    }

    public static func isGenerated(_ path: String) -> Bool {
        let lowered = path.lowercased()
        let name = (lowered as NSString).lastPathComponent
        let lockFiles = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "package.resolved", "cargo.lock",
                         "podfile.lock", "gemfile.lock", "poetry.lock", "go.sum", "composer.lock"]
        if lockFiles.contains(name) { return true }
        let folders = lowered.split(separator: "/").dropLast().map(String.init)
        if folders.contains(where: { ["dist", "build", "generated", "vendor", "node_modules", "__generated__"].contains($0) }) {
            return true
        }
        return name.contains(".min.") || name.contains(".generated.") || name.contains(".pb.") || name.hasSuffix(".snap")
            || name.hasSuffix(".map") || lowered.contains("/generated/")
    }
}
