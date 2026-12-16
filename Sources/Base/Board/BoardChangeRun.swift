import Foundation

/// One change run in a board's folder: `HEAD` at start and end and the commits between.
public struct BoardChangeRun: Codable, Sendable, Equatable {
    public let runID: UUID
    public let startSHA: String
    /// `nil` while running.
    public var endSHA: String?
    /// Newest first: short SHA, space, subject.
    public var commits: [String]
    public let startedAt: Date
    public var endedAt: Date?

    public init(runID: UUID, startSHA: String, endSHA: String? = nil, commits: [String] = [],
                startedAt: Date = Date(), endedAt: Date? = nil) {
        self.runID = runID
        self.startSHA = startSHA
        self.endSHA = endSHA
        self.commits = commits
        self.startedAt = startedAt
        self.endedAt = endedAt
    }

    /// `HEAD` for a run still working.
    public var range: String { "\(startSHA)..\(endSHA ?? "HEAD")" }
    public var shortRange: String { "\(startSHA.prefix(7))..\(endSHA.map { String($0.prefix(7)) } ?? "HEAD")" }
}

extension Board {
    public static let changeRunLimit = 20

    /// What "show me the diff" reads.
    public var latestChangeRun: BoardChangeRun? { changeRuns?.last }

    public func changeRun(_ runID: UUID) -> BoardChangeRun? {
        changeRuns?.last { $0.runID == runID }
    }
}

/// Diff island for one change run: commits, committed hunks, then uncommitted hunks. Runs no git.
public enum BoardChangeDiffIsland {
    /// The rest are counted in a line.
    public static let hunkLimit = 60
    public static let hunkCharacters = 6_000

    public static func islandID(_ run: BoardChangeRun) -> String {
        "rundiff-" + run.runID.uuidString.lowercased().prefix(8)
    }

    public static func title(_ run: BoardChangeRun) -> String {
        "Changes " + run.shortRange
    }

    public static func text(run: BoardChangeRun, branch: String, commits: [String],
                            committed: String, uncommitted: String) -> String {
        var statements: [String] = []
        var root = ["header"]
        func s(_ text: String) -> String { OpenUILang.string(text) }
        func add(_ id: String, _ expr: String) { statements.append(OpenUILang.statement(id, expr)) }
        let count = commits.count == 1 ? "1 commit" : "\(commits.count) commits"
        add("header", "CardHeader(\(s(title(run))), \(s("\(branch) · \(count)")))")

        if !commits.isEmpty {
            var items: [String] = []
            for (index, line) in commits.enumerated() {
                let sha = String(line.prefix { $0 != " " })
                let subject = line.dropFirst(sha.count).trimmingCharacters(in: .whitespaces)
                let id = "c\(index)"
                add(id, "ListItem(\(s(sha + "  " + subject)))")
                items.append(id)
            }
            add("commits_h", "TextContent(\(s("Commits")), \(s("small-heavy")))")
            add("commits", "ListBlock(\(OpenUILang.list(items)))")
            root += ["commits_h", "commits"]
        }

        var shown = 0
        var dropped = 0
        func section(_ id: String, _ heading: String, _ note: String, _ diff: String) {
            let hunks = self.hunks(diff)
            guard !hunks.isEmpty else { return }
            add(id + "_h", "TextContent(\(s(heading)), \(s("small-heavy")))")
            root.append(id + "_h")
            for (index, hunk) in hunks.enumerated() {
                guard shown < hunkLimit else { dropped += 1; continue }
                let body = hunk.hunk.count > hunkCharacters
                    ? String(hunk.hunk.prefix(hunkCharacters)) + "\n …" : hunk.hunk
                let did = "\(id)\(index)"
                add(did, "Diff(\(s(hunk.file)), \(s(note)), \(s(body)), true)")
                root.append(did)
                shown += 1
            }
        }
        section("d", "Committed", "Committed in \(run.shortRange)", committed)
        section("u", "Uncommitted", "Not committed yet", uncommitted)
        if dropped > 0 {
            add("more", "TextContent(\(s("\(dropped) more hunks not shown.")), \(s("small")))")
            root.append("more")
        }
        if shown == 0 {
            add("none", "TextContent(\(s("No changes in this range.")))")
            root.append("none")
        }
        return ([OpenUILang.statement("root", "Card(\(OpenUILang.list(root)))")] + statements)
            .joined(separator: "\n")
    }

    /// File is the `+++ b/` name, or `--- a/` for a deleted file.
    public static func hunks(_ diff: String) -> [(file: String, hunk: String)] {
        var out: [(file: String, hunk: String)] = []
        var file = ""
        var oldFile = ""
        var current: [String] = []
        func flush() {
            if !current.isEmpty { out.append((file.isEmpty ? oldFile : file, current.joined(separator: "\n"))) }
            current = []
        }
        // Drop CRs first: Swift reads "\r\n" as one Character, and the island's escaping covers only quotes, backslashes, newlines.
        let plain = diff.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "")
        for raw in plain.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("diff --git ") {
                flush()
                file = ""
                oldFile = ""
            } else if line.hasPrefix("--- "), current.isEmpty {
                oldFile = name(line.dropFirst(4))
            } else if line.hasPrefix("+++ "), current.isEmpty {
                file = name(line.dropFirst(4))
            } else if line.hasPrefix("@@") {
                flush()
                current = [line]
            } else if !current.isEmpty, line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix(" ")
                        || line.hasPrefix("\\") {
                current.append(line)
            }
        }
        flush()
        return out
    }

    private static func name(_ text: Substring) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "/dev/null" { return "" }
        if trimmed.hasPrefix("a/") || trimmed.hasPrefix("b/") { return String(trimmed.dropFirst(2)) }
        return trimmed
    }
}
