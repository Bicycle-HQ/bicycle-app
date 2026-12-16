import Base
import Runtime
import KnowledgeBase
import CryptoKit
import Foundation

/// A board's working tree at one instant, for runs with no readable transcript: capture before and after, then
/// difference. Plain porcelain strings rather than a parsed model.
public struct WorkTreeSnapshot: Sendable, Equatable {
    /// `git status --porcelain`, untracked files included; this, not `diff`, decides what changed.
    public let status: String
    /// `git diff --stat`, for the line count only.
    public let diffStat: String
    /// `git rev-parse HEAD`, or empty. The only evidence when a brief ends by committing.
    public let head: String

    public init(status: String, diffStat: String, head: String) {
        self.status = status
        self.diffStat = diffStat
        self.head = head
    }

    /// A card is read at a glance; forty file names is a diff, not a summary.
    public static let maxNamedChanges = 20

    /// A hung git must not hold the work queue; the outcome is built with less evidence.
    public static let commandTimeout: TimeInterval = 10

    /// Never fails: no repository or no git yields an empty snapshot, which reads as "nothing changed". Blocking.
    public static func capture(cwd: String) -> WorkTreeSnapshot {
        WorkTreeSnapshot(
            status: git(["status", "--porcelain"], in: cwd),
            diffStat: git(["diff", "--stat"], in: cwd),
            head: git(["rev-parse", "HEAD"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    /// A commit of the working tree (`git stash create`, which writes no ref), else HEAD.
    public struct Baseline: Sendable, Equatable {
        public var commit: String
        public var untracked: Set<String>
        public var head: String
        public var branch: String
        /// Content digests of paths dirty at the start, so the person's edits are not taken for the run's.
        public var dirtyStates: [String: String] = [:]
        /// Without it the run's files cannot be told from the person's.
        public var statusKnown = false
    }

    /// Nil when `cwd` is not a repository. Blocking.
    public static func baseline(cwd: String) -> Baseline? {
        let head = (gitOrNil(["rev-parse", "HEAD"], in: cwd, step: "start") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !head.isEmpty else { return nil }
        let stash = git(["stash", "create"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        var baseline = Baseline(commit: stash.isEmpty ? head : stash, untracked: untracked(cwd), head: head,
                                branch: branch(cwd))
        let root = toplevel(cwd, step: "start")
        let dirty = dirtyPaths(cwd, step: "start")
        if let root, let dirty {
            baseline.statusKnown = true
            for path in dirty { baseline.dirtyStates[path] = digest(root: root, path: path) }
        } else {
            Trace.line("worktree status unknown step=start cwd=\(cwd) toplevel=\(root == nil ? "failed" : "ok")"
                       + " status=\(dirty == nil ? "failed" : "ok")")
        }
        return baseline
    }

    public struct Change: Sendable, Equatable {
        public var diff: String
        public var kind: PullRequestRef.SubjectKind
        public var branch: String
        /// Relative to the repository root; paths dirty at the start with unchanged content are left out.
        public var touched: [String] = []
        /// When false, nobody can tell the run's files from the person's.
        public var touchedKnown = false
    }

    /// Blocking. The diff covers only paths the run touched; the person's own uncommitted edits are left out,
    /// even when `git stash create` gave no baseline commit.
    public static func change(since baseline: Baseline, cwd: String) -> Change {
        let branch = branch(cwd)
        let head = git(["rev-parse", "HEAD"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        let added = untracked(cwd).subtracting(baseline.untracked)
        guard baseline.statusKnown else {
            Trace.line("worktree status unknown step=final cwd=\(cwd) reason=start-status-unknown")
            return Change(diff: "", kind: .localChange, branch: branch, touched: [], touchedKnown: false)
        }
        let rootNow = toplevel(cwd, step: "final")
        let dirtyAtEnd = dirtyPaths(cwd, step: "final")
        guard let root = rootNow, let dirtyNow = dirtyAtEnd else {
            Trace.line("worktree status unknown step=final cwd=\(cwd) toplevel=\(rootNow == nil ? "failed" : "ok")"
                       + " status=\(dirtyAtEnd == nil ? "failed" : "ok")")
            return Change(diff: "", kind: .localChange, branch: branch, touched: [], touchedKnown: false)
        }
        var touched = Set<String>()
        for path in dirtyNow {
            if let before = baseline.dirtyStates[path] {
                if digest(root: root, path: path) != before { touched.insert(path) }
            } else {
                touched.insert(path)
            }
        }
        let dirtySet = Set(dirtyNow)
        for path in baseline.dirtyStates.keys where !dirtySet.contains(path) { touched.insert(path) }
        if !baseline.head.isEmpty, !head.isEmpty, head != baseline.head {
            let committed = git(["diff", "--name-only", "-z", baseline.head, head], in: root)
            for path in committed.split(separator: "\0").map(String.init) where !path.isEmpty { touched.insert(path) }
        }
        let prefix = git(["rev-parse", "--show-prefix"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        let inside = touched.filter { prefix.isEmpty || $0.hasPrefix(prefix) }.sorted()
        guard !inside.isEmpty else {
            return Change(diff: "", kind: .localChange, branch: branch, touched: [], touchedKnown: true)
        }
        let untrackedNow = Set(git(["ls-files", "--others", "--exclude-standard", "-z"], in: root)
            .split(separator: "\0").map(String.init))
        let trackedTouched = inside.filter { !untrackedNow.contains($0) }
        var text = ""
        if !trackedTouched.isEmpty {
            text = git(["diff", "--no-color", baseline.commit, "--"] + trackedTouched.map { ":(top,literal)" + $0 },
                       in: root)
        }
        for file in inside.filter(untrackedNow.contains).prefix(50) {
            text += git(["diff", "--no-color", "--no-index", "--", "/dev/null", file], in: root, ok: [0, 1])
        }
        let kind: PullRequestRef.SubjectKind
        if branch != baseline.branch { kind = .branch }
        else if head != baseline.head, added.isEmpty, git(["status", "--porcelain", "--untracked-files=no"], in: cwd)
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { kind = .commit }
        else { kind = .localChange }
        return Change(diff: text, kind: kind, branch: branch, touched: inside, touchedKnown: true)
    }

    /// `known` is false when git could not tell the run's files from the person's. Blocking.
    public struct MeasuredFiles: Sendable, Equatable {
        public var known: Bool
        public var files: [RunMeasurement.File]
        public var commits: Int
    }

    public static func measuredFiles(since baseline: Baseline, cwd: String) -> MeasuredFiles {
        let made = change(since: baseline, cwd: cwd)
        let head = git(["rev-parse", "HEAD"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
        var commits = 0
        if !baseline.head.isEmpty, !head.isEmpty, head != baseline.head {
            commits = Int(git(["rev-list", "--count", "\(baseline.head)..\(head)"], in: cwd)
                .trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        }
        guard made.touchedKnown, !made.touched.isEmpty, let root = toplevel(cwd, step: "final") else {
            return MeasuredFiles(known: made.touchedKnown, files: [], commits: commits)
        }
        let untrackedNow = Set(git(["ls-files", "--others", "--exclude-standard", "-z"], in: root)
            .split(separator: "\0").map(String.init))
        var counts: [String: (Int?, Int?)] = [:]
        let tracked = made.touched.filter { !untrackedNow.contains($0) }
        if !tracked.isEmpty {
            let numstat = git(["diff", "--numstat", baseline.commit, "--"] + tracked.map { ":(top,literal)" + $0 }, in: root)
            for line in numstat.split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: "\t", maxSplits: 2).map(String.init)
                guard fields.count == 3 else { continue }
                counts[fields[2]] = (Int(fields[0]), Int(fields[1]))
            }
        }
        let files = made.touched.map { path -> RunMeasurement.File in
            if let pair = counts[path] { return .init(path: path, added: pair.0, removed: pair.1) }
            if untrackedNow.contains(path) {
                let text = (try? String(contentsOfFile: (root as NSString).appendingPathComponent(path), encoding: .utf8))
                return .init(path: path, added: text.map { $0.split(whereSeparator: \.isNewline).count }, removed: text == nil ? nil : 0)
            }
            return .init(path: path, added: 0, removed: 0)
        }
        return MeasuredFiles(known: true, files: files, commits: commits)
    }

    private static func branch(_ cwd: String) -> String {
        git(["rev-parse", "--abbrev-ref", "HEAD"], in: cwd).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `step` (`start` or `final`) names the call in the trace when git fails.
    private static func toplevel(_ cwd: String, step: String) -> String? {
        let root = (gitOrNil(["rev-parse", "--show-toplevel"], in: cwd, step: step) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return root.isEmpty ? nil : root
    }

    /// Relative to the repository root. Nil when git did not answer.
    private static func dirtyPaths(_ cwd: String, step: String) -> [String]? {
        guard let output = gitOrNil(["status", "--porcelain=v1", "-z", "--untracked-files=all"], in: cwd, step: step)
        else { return nil }
        var paths: [String] = []
        var skipNext = false
        for record in output.split(separator: "\0", omittingEmptySubsequences: true) {
            if skipNext { skipNext = false; continue }
            guard record.count > 3 else { continue }
            let code = record.prefix(2)
            paths.append(String(record.dropFirst(3)))
            // A rename or copy carries its old path as the next record.
            if code.contains("R") || code.contains("C") { skipNext = true }
        }
        return paths
    }

    private static func digest(root: String, path: String) -> String {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)
        guard let data = try? Data(contentsOf: url) else { return "missing" }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func untracked(_ cwd: String) -> Set<String> {
        Set(git(["ls-files", "--others", "--exclude-standard"], in: cwd)
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty })
    }

    private static func git(_ args: [String], in cwd: String, ok: Set<Int32> = [0]) -> String {
        gitOrNil(args, in: cwd, ok: ok) ?? ""
    }

    /// With `step`, a failure traces its exit status and output, so `known=false` names its cause.
    private static func gitOrNil(_ args: [String], in cwd: String, ok: Set<Int32> = [0],
                                 step: String? = nil) -> String? {
        func failed(_ reason: String) -> String? {
            if let step {
                Trace.line("worktree git failed step=\(step) args=\"\(args.joined(separator: " "))\" cwd=\(cwd) \(reason)")
            }
            return nil
        }
        let binary = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let binary else { return failed("reason=no-git-binary") }
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: binary, args: args, idleTimeout: commandTimeout, readerGrace: 5,
                label: ProcessRunner.lookupLabel,
                currentDirectory: URL(fileURLWithPath: cwd, isDirectory: true))
        } catch {
            return failed("reason=run-error error=\"\(String(describing: error).prefix(200))\"")
        }
        guard ok.contains(output.status) else {
            let stderr = String(decoding: output.stderr, as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ").prefix(300)
            let stdout = String(decoding: output.stdout, as: UTF8.self)
                .replacingOccurrences(of: "\n", with: " ").prefix(120)
            return failed("reason=exit exit=\(output.status) stderr=\"\(stderr)\" stdout=\"\(stdout)\"")
        }
        return String(decoding: output.stdout, as: UTF8.self)
    }

    // MARK: - Differencing

    /// Only paths whose status differs from before count, so the person's own edits are never the agent's.
    /// Never empty: `Digest` expects "nothing changed" as prose (`Digest.statesNothing`).
    public static func changes(from before: WorkTreeSnapshot, to after: WorkTreeSnapshot) -> [String] {
        let old = entries(in: before.status)
        var described: [String] = []
        for entry in parsed(after.status) where old[entry.path] != entry.code {
            described.append("\(verb(for: entry.code)) \(entry.path)")
        }

        // Only when the porcelain diff found nothing, or a commit of this run's edits is reported twice.
        if described.isEmpty, !before.head.isEmpty, !after.head.isEmpty, before.head != after.head {
            described.append("Committed — HEAD moved from \(short(before.head)) to \(short(after.head))")
        }

        guard !described.isEmpty else {
            return ["Nothing changed in the working tree during this run."]
        }
        guard described.count > maxNamedChanges else { return described }
        let remainder = described.count - maxNamedChanges
        return Array(described.prefix(maxNamedChanges))
            + ["…and \(remainder) more file\(remainder == 1 ? "" : "s")"]
    }

    /// git's own summary of the change, written by measurement rather than by a model.
    public static func verification(from before: WorkTreeSnapshot, to after: WorkTreeSnapshot) -> String {
        let summary = after.diffStat
            .split(separator: "\n").last
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        if !summary.isEmpty, summary.contains("changed") {
            return "Bicycle compared the working tree before and after the run. git reports: \(summary)."
        }
        if before.status != after.status || (before.head != after.head && !after.head.isEmpty) {
            return "Bicycle compared the working tree before and after the run; "
                 + "git status changed, but git diff --stat reported no tracked-file edits "
                 + "(new files and commits do not appear there)."
        }
        return "Bicycle compared the working tree before and after the run; it is unchanged."
    }

    // MARK: - Porcelain

    private struct Entry {
        let code: String
        let path: String
    }

    /// `git status --porcelain` v1. A rename's `old -> new` path is kept whole.
    private static func entries(in status: String) -> [String: String] {
        var result: [String: String] = [:]
        for entry in parsed(status) { result[entry.path] = entry.code }
        return result
    }

    private static func parsed(_ status: String) -> [Entry] {
        status.split(separator: "\n").compactMap { line in
            guard line.count > 3 else { return nil }
            let code = String(line.prefix(2))
            let path = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            guard !path.isEmpty else { return nil }
            return Entry(code: code, path: path)
        }
    }

    /// Only the first non-space character is read: `A ` and ` A` are both an addition.
    private static func verb(for code: String) -> String {
        if code == "??" { return "Added" }
        guard let letter = code.first(where: { $0 != " " }) else { return "Modified" }
        switch letter {
        case "A": return "Added"
        case "D": return "Deleted"
        case "R": return "Renamed"
        case "C": return "Copied"
        default: return "Modified"
        }
    }

    private static func short(_ sha: String) -> String { String(sha.prefix(7)) }
}
