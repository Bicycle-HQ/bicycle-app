import Base
import Foundation
import Synchronization

public struct DocClaimSource: Sendable, Equatable {
    /// Relative to the repo root.
    public var path: String
    public var lastCommit: Date?
    /// Commits since the doc's last edit that changed something other than Markdown.
    public var codeCommitsSince: Int
    /// Names the doc gives (backticked, or CamelCase) that no source file has.
    public var missingNames: [String]
    public var excerpt: String
}

/// Code is the ground truth; docs are claims, and this says how far each may have drifted. Blocking.
public enum DocsFreshness {
    static let namesChecked = 20
    static let excerptLength = 800
    static let sourceSearchLimit = 20_000_000

    public static func candidates(root: String) -> [String] {
        let fm = FileManager.default
        var out: [String] = []
        let top = ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted()
        out += top.filter { $0.uppercased().hasPrefix("README") || $0.uppercased().hasPrefix("ARCHITECTURE") }
        out += ["CLAUDE.md", "AGENTS.md"].filter { top.contains($0) }
        let docs = ((try? fm.contentsOfDirectory(atPath: root + "/docs")) ?? []).sorted()
        out += docs.filter { $0.lowercased().hasPrefix("architecture") }.map { "docs/" + $0 }
        let adrs = ((try? fm.contentsOfDirectory(atPath: root + "/docs/adr")) ?? []).sorted()
        out += adrs.filter { $0.hasSuffix(".md") }.prefix(10).map { "docs/adr/" + $0 }
        return out.filter { var dir: ObjCBool = false; return fm.fileExists(atPath: root + "/" + $0, isDirectory: &dir) && !dir.boolValue }
    }

    public static func sources(root: String, run: any CommandRunning = LiveCommandRunner()) -> [DocClaimSource] {
        let paths = candidates(root: root)
        guard !paths.isEmpty else { return [] }
        func git(_ args: [String]) -> String? {
            QuickGit.output(args, in: root)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let texts = paths.map { (try? String(contentsOfFile: root + "/" + $0, encoding: .utf8)) ?? "" }
        let namesByDoc = texts.map { Array(Self.names(in: $0).prefix(namesChecked)) }
        // Searching the source per name took ~30 s on a real repo; one `git grep` answers every name at once.
        let allNames = Array(Set(namesByDoc.joined())).sorted()
        let found = allNames.isEmpty ? [] : Self.namesInCode(allNames, root: root, run: run)
        return paths.indices.map { index in
            let path = paths[index]
            let text = texts[index]
            var lastCommit: Date?
            var since = 0
            if let log = git(["log", "-1", "--format=%H %cI", "--", path]), !log.isEmpty {
                let parts = log.split(separator: " ")
                if parts.count == 2 {
                    lastCommit = ISO8601DateFormatter().date(from: String(parts[1]))
                    since = Int(git(["rev-list", "--count", "\(parts[0])..HEAD", "--", ".", ":(exclude)*.md"]) ?? "") ?? 0
                }
            }
            let missing = namesByDoc[index].filter { !found.contains($0) }
            return DocClaimSource(path: path, lastCommit: lastCommit, codeCommitsSince: since, missingNames: missing,
                                  excerpt: String(text.prefix(excerptLength)))
        }
    }

    /// One quiet `git grep -q` per name, run side by side: `-o` output overran the cap. Outside git, a file scan.
    static func namesInCode(_ names: [String], root: String, run: any CommandRunning) -> Set<String> {
        let inRepo = QuickGit.output(["rev-parse", "--is-inside-work-tree"], in: root)?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        guard inRepo else {
            let code = sourceText(root: root)
            return Set(names.filter { code.contains($0) })
        }
        let hits = Mutex<Set<String>>([])
        DispatchQueue.concurrentPerform(iterations: names.count) { index in
            let name = names[index]
            // Exit 0 (found) gives "", exit 1 (not found) reads as `nil`.
            let args = ["grep", "-q", "-F", "-I", "-e", name, "--", ".",
                        ":(exclude)*.md", ":(exclude)*.markdown", ":(exclude)*.txt"]
            if QuickGit.output(args, in: root) != nil {
                hits.withLock { _ = $0.insert(name) }
            }
        }
        return hits.withLock { $0 }
    }

    public static func summary(root: String, run: any CommandRunning = LiveCommandRunner(), cap: Int) -> String {
        let docs = sources(root: root, run: run)
        guard !docs.isEmpty else { return "" }
        let day = DateFormatter()
        day.dateFormat = "yyyy-MM-dd"
        day.locale = Locale(identifier: "en_US_POSIX")
        var blocks: [String] = []
        for doc in docs {
            var head = doc.path + " — " + (doc.lastCommit.map { "last edited \(day.string(from: $0)), \(doc.codeCommitsSince) code commits since" } ?? "not committed")
            if !doc.missingNames.isEmpty { head += ", names not found: " + doc.missingNames.joined(separator: ", ") }
            blocks.append(head + "\n" + doc.excerpt)
        }
        let text = "DOCS (claims to check against the code):\n" + blocks.joined(separator: "\n\n")
        return text.count > cap ? String(text.prefix(cap)) + "…" : text
    }

    static func names(in text: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ name: String) {
            guard name.count >= 3, !seen.contains(name) else { return }
            seen.insert(name); out.append(name)
        }
        let backticked = try? NSRegularExpression(pattern: "`([A-Za-z_][A-Za-z0-9_]{2,})`")
        let camel = try? NSRegularExpression(pattern: "\\b[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]+)+\\b")
        let range = NSRange(text.startIndex..., in: text)
        var found: [(Int, String)] = []
        backticked?.enumerateMatches(in: text, range: range) { m, _, _ in
            if let m, let r = Range(m.range(at: 1), in: text) { found.append((m.range.location, String(text[r]))) }
        }
        camel?.enumerateMatches(in: text, range: range) { m, _, _ in
            if let m, let r = Range(m.range, in: text) { found.append((m.range.location, String(text[r]))) }
        }
        for (_, name) in found.sorted(by: { $0.0 < $1.0 }) { add(name) }
        return out
    }

    static func sourceText(root: String) -> String {
        let base = URL(fileURLWithPath: root)
        var text = ""
        let enumerator = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                                                        options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            if graphSkippedFolders.contains(url.lastPathComponent) { enumerator?.skipDescendants(); continue }
            // Never into Desktop, Downloads, … from outside them (`ProtectedFolders`).
            if ProtectedFolders.shouldSkip(url.path, root: base.path) { enumerator?.skipDescendants(); continue }
            let ext = url.pathExtension.lowercased()
            guard !["md", "markdown", "txt", "png", "jpg", "pdf", "gif", ""].contains(ext),
                  let body = try? String(contentsOf: url, encoding: .utf8) else { continue }
            text += body + "\n"
            if text.utf8.count > sourceSearchLimit { break }
        }
        return text
    }
}

/// Each kept for `ttl`. The `held` forms never block: a stale or missing entry is reread in the background.
public enum CodebaseQuickSources {
    public static let ttl: TimeInterval = 30
    private struct Entry { var at: Date; var text: String?; var refreshing: Bool }
    private static let cache = Mutex<[String: Entry]>([:])

    static func blocking(_ key: String, _ make: () -> String?) -> String? {
        if let held = cache.withLock({ $0[key] }), Date().timeIntervalSince(held.at) < ttl { return held.text }
        let text = make()
        cache.withLock { $0[key] = Entry(at: Date(), text: text, refreshing: false) }
        return text
    }

    static func held(_ key: String, _ make: @escaping @Sendable () -> String?) -> String? {
        let now = Date()
        let (text, start) = cache.withLock { cache -> (String?, Bool) in
            let entry = cache[key]
            let stale = entry.map { now.timeIntervalSince($0.at) > ttl } ?? true
            let start = stale && !(entry?.refreshing ?? false)
            if start { cache[key] = Entry(at: entry?.at ?? .distantPast, text: entry?.text, refreshing: true) }
            return (entry?.text, start)
        }
        if start {
            Task.detached(priority: .utility) {
                let made = make()
                cache.withLock { $0[key] = Entry(at: Date(), text: made, refreshing: false) }
            }
        }
        return text
    }

    /// Blocking.
    public static func graph(folder: String, cap: Int) -> String? {
        blocking("graph|\(cap)|" + folder) { makeGraph(folder, cap) }
    }

    /// `nil` when the folder has no docs. Blocking.
    public static func docs(folder: String, cap: Int) -> String? {
        blocking("docs|\(cap)|" + folder) { makeDocs(folder, cap) }
    }

    /// Never blocks.
    public static func heldGraph(folder: String, cap: Int) -> String? {
        held("graph|\(cap)|" + folder) { makeGraph(folder, cap) }
    }

    /// Never blocks.
    public static func heldDocs(folder: String, cap: Int) -> String? {
        held("docs|\(cap)|" + folder) { makeDocs(folder, cap) }
    }

    static func makeGraph(_ folder: String, _ cap: Int) -> String? {
        DependencyGraphBuilder().summary(root: folder, cap: cap).text
    }

    static func makeDocs(_ folder: String, _ cap: Int) -> String? {
        let text = DocsFreshness.summary(root: folder, cap: cap)
        return text.isEmpty ? nil : text
    }
}

/// Runs `git` directly with a hard timeout: `ProcessRunner`'s reader grace after each exit made this take 10–25 s.
enum QuickGit {
    static let timeout: TimeInterval = 5

    /// `nil` on failure, timeout, or `grep` finding nothing.
    static func output(_ args: [String], in folder: String) -> String? {
        guard let binary = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: folder, isDirectory: true)
        SpawnLog.note(label: "docs-freshness", binary: binary, args: args, directory: folder)
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        killer.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
