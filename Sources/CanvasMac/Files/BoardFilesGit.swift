import AppKit
import Base
import Foundation
import Runtime
import Work

/// Every function blocks: call off the main actor. Reads use `GIT_OPTIONAL_LOCKS=0` so a refresh never collides with the agent's git.
enum BoardFilesGit {
    static let fileLimit = 500
    static let diffByteCap = AppModel.runDiffCap
    static let largeLineCount = 1500
    static let fileViewCap = 1_000_000
    static let treeLimit = 20_000

    struct Result: Sendable {
        var status: Int32
        var stdout: Data
        var stderr: String
        var text: String { String(decoding: stdout, as: UTF8.self) }
        var ok: Bool { status == 0 }
    }

    static let binary: String? = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
        .first(where: { FileManager.default.isExecutableFile(atPath: $0) })

    static func run(_ args: [String], in root: String, reading: Bool = true, input: Data? = nil,
                    timeout: TimeInterval = 15) -> Result {
        guard let binary else { return Result(status: -1, stdout: Data(), stderr: "git not found") }
        let full = ["-c", "core.quotepath=off", "-c", "core.autocrlf=false", "--no-pager"] + args
        do {
            let out = try ProcessRunner.run(
                binary: binary, args: full, idleTimeout: timeout, readerGrace: 1, label: ProcessRunner.lookupLabel,
                input: input.map { .data($0) } ?? .devNull,
                currentDirectory: URL(fileURLWithPath: root, isDirectory: true),
                environmentOverrides: reading ? ["GIT_OPTIONAL_LOCKS": "0"] : [:])
            return Result(status: out.status, stdout: out.stdout, stderr: String(decoding: out.stderr, as: UTF8.self))
        } catch {
            return Result(status: -1, stdout: Data(), stderr: "\(error)")
        }
    }

    /// Retried 200/400/800 ms while another git holds `index.lock`. The lock is never deleted.
    static func write(_ args: [String], in root: String, input: Data? = nil) -> Result {
        var result = run(args, in: root, reading: false, input: input)
        for delay in [200, 400, 800] where !result.ok && result.stderr.contains("index.lock") {
            usleep(useconds_t(delay * 1000))
            result = run(args, in: root, reading: false, input: input)
        }
        return result
    }

    static func line(_ args: [String], in root: String) -> String? {
        let r = run(args, in: root)
        guard r.ok else { return nil }
        let t = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    static func toplevel(_ folder: String) -> String? { line(["rev-parse", "--show-toplevel"], in: folder) }

    static func gitDirs(_ root: String) -> (gitDir: String, commonDir: String)? {
        guard let text = line(["rev-parse", "--git-dir", "--git-common-dir"], in: root) else { return nil }
        let parts = text.split(separator: "\n").map(String.init)
        guard parts.count >= 2 else { return nil }
        func abs(_ p: String) -> String { p.hasPrefix("/") ? p : (root as NSString).appendingPathComponent(p) }
        return (abs(parts[0]), abs(parts[1]))
    }

    // MARK: Scope ranges

    struct Range: Sendable {
        var args: [String]
        var includesUntracked: Bool
        var label: String
    }

    static func range(for scope: FilesScope, root: String, run changeRun: BoardChangeRun?) -> Range? {
        let head = line(["rev-parse", "--short", "HEAD"], in: root)
        switch scope {
        case .unstaged:
            return Range(args: [], includesUntracked: true, label: "vs index · HEAD \(head ?? "none")")
        case .staged:
            return Range(args: ["--cached"], includesUntracked: false, label: "vs HEAD \(head ?? "none")")
        case .lastCommit:
            guard let parent = line(["rev-parse", "--short", "HEAD~1"], in: root) else { return nil }
            return Range(args: ["HEAD~1", "HEAD"], includesUntracked: false, label: "vs HEAD~1 \(parent)")
        case .branch:
            guard let (base, name) = branchBase(root) else { return nil }
            return Range(args: [base], includesUntracked: true, label: "vs \(name) \(base.prefix(7))")
        case .lastRun:
            guard let changeRun else { return nil }
            let spec = AppModel.rangeSpec(for: changeRun)
            let f = DateFormatter(); f.dateFormat = "HH:mm"
            return Range(args: spec.diffArgs, includesUntracked: spec.againstWorkingTree,
                         label: "vs \(changeRun.startSHA.prefix(7)) · run started \(f.string(from: changeRun.startedAt))")
        }
    }

    static func branchBase(_ root: String) -> (String, String)? {
        var candidates: [String] = []
        if let ref = line(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: root) { candidates.append(ref) }
        candidates += ["origin/main", "main", "origin/develop", "develop", "origin/master", "master"]
        for name in candidates {
            if let base = line(["merge-base", "HEAD", name], in: root) { return (base, name) }
        }
        return nil
    }

    // MARK: List

    struct ListRead: Sendable {
        var changes: [FileChange]
        var label: String
        var untracked: Set<String> = []
    }

    static func list(root: String, range: Range) -> ListRead {
        let base = ["diff", "--no-color", "--no-ext-diff", "-M"]
        let numstat = fields(run(base + ["--numstat", "-z"] + range.args, in: root).stdout)
        let nameStatus = fields(run(base + ["--name-status", "-z"] + range.args, in: root).stdout)

        var statuses: [String: (FileChangeStatus, String?)] = [:]
        var i = 0
        while i < nameStatus.count {
            let code = nameStatus[i]
            if code.hasPrefix("R") || code.hasPrefix("C"), i + 2 < nameStatus.count {
                statuses[nameStatus[i + 2]] = (.renamed, nameStatus[i + 1]); i += 3
            } else if i + 1 < nameStatus.count {
                let s: FileChangeStatus = code.hasPrefix("A") ? .added : code.hasPrefix("D") ? .deleted : .modified
                statuses[nameStatus[i + 1]] = (s, nil); i += 2
            } else { break }
        }

        var changes: [FileChange] = []
        i = 0
        while i < numstat.count, changes.count < fileLimit {
            let cols = numstat[i].split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard cols.count == 3 else { i += 1; continue }
            var path = String(cols[2]); var old: String?
            if path.isEmpty, i + 2 < numstat.count { old = numstat[i + 1]; path = numstat[i + 2]; i += 3 } else { i += 1 }
            let isBinary = cols[0] == "-"
            let known = statuses[path]
            changes.append(FileChange(path: path, oldPath: old ?? known?.1,
                                      status: isBinary ? .binary : known?.0 ?? .modified,
                                      added: Int(cols[0]) ?? 0, removed: Int(cols[1]) ?? 0, isGenerated: false))
        }
        var untrackedSet: Set<String> = []
        if range.includesUntracked {
            for path in untracked(root) where changes.count < fileLimit {
                untrackedSet.insert(path)
                let (lines, binary) = countLines((root as NSString).appendingPathComponent(path))
                changes.append(FileChange(path: path, oldPath: nil, status: binary ? .binary : .untracked,
                                          added: lines, removed: 0, isGenerated: false))
            }
        }
        let generated = generatedPaths(root: root, paths: changes.map(\.path))
        for k in changes.indices where generated.contains(changes[k].path) || looksGenerated(changes[k].path) {
            changes[k].isGenerated = true
        }
        changes.sort { $0.path < $1.path }
        return ListRead(changes: changes, label: range.label, untracked: untrackedSet)
    }

    static func untracked(_ root: String) -> [String] {
        fields(run(["ls-files", "-z", "--others", "--exclude-standard"], in: root).stdout)
    }

    static func fields(_ data: Data) -> [String] {
        data.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
            .map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
    }

    private static func countLines(_ path: String) -> (Int, Bool) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return (0, false) }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: fileViewCap)) ?? Data()
        if data.prefix(8000).contains(0) { return (0, true) }
        let count = data.reduce(0) { $1 == 0x0A ? $0 + 1 : $0 }
        return (data.last == 0x0A || data.isEmpty ? count : count + 1, false)
    }

    static let lockfiles: Set<String> = ["package-lock.json", "yarn.lock", "pnpm-lock.yaml", "Package.resolved",
                                         "Cargo.lock", "Gemfile.lock", "poetry.lock", "composer.lock", "go.sum",
                                         "Podfile.lock", "uv.lock", "bun.lockb", "flake.lock"]

    static func looksGenerated(_ path: String) -> Bool {
        let name = (path as NSString).lastPathComponent
        if lockfiles.contains(name) || name.contains(".min.") { return true }
        let parts = path.split(separator: "/")
        return parts.dropLast().contains { $0 == "dist" || $0 == "build" }
    }

    static func generatedPaths(root: String, paths: [String]) -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let input = Data(paths.joined(separator: "\0").utf8) + Data([0])
        let out = fields(run(["check-attr", "-z", "--stdin", "linguist-generated"], in: root, input: input).stdout)
        var found: Set<String> = []
        var i = 0
        while i + 2 < out.count {
            if out[i + 2] == "set" || out[i + 2] == "true" { found.insert(out[i]) }
            i += 3
        }
        return found
    }

    // MARK: One file

    static func fileDiff(root: String, range: Range, change: FileChange) -> ParsedFileDiff? {
        if change.status == .binary {
            return ParsedFileDiff(diff: FileDiff(path: change.path, hunks: [], isLarge: false, isBinary: true),
                                  oldPath: change.oldPath, header: Data(), rawHunks: [])
        }
        var paths = [change.path]
        if let old = change.oldPath { paths.insert(old, at: 0) }
        let result = change.status == .untracked
            ? run(["diff", "--no-color", "--no-ext-diff", "--no-index", "--", "/dev/null", change.path], in: root)
            : run(["diff", "--no-color", "--no-ext-diff", "-M", "-U3"] + range.args + ["--"] + paths, in: root)
        let isLarge = change.added + change.removed > largeLineCount
        if result.stdout.count > diffByteCap {
            return ParsedFileDiff(diff: FileDiff(path: change.path, hunks: [], isLarge: true, isBinary: false),
                                  oldPath: change.oldPath, header: Data(), rawHunks: [])
        }
        var parsed = UnifiedDiffParser.parse(result.stdout).first(where: { $0.diff.path == change.path })
            ?? UnifiedDiffParser.parse(result.stdout).first
            ?? ParsedFileDiff(diff: FileDiff(path: change.path, hunks: [], isLarge: false, isBinary: false),
                              oldPath: change.oldPath, header: Data(), rawHunks: [])
        parsed.diff.path = change.path
        parsed.diff.isLarge = isLarge
        return parsed
    }

    static func isBinaryFile(_ path: String) -> Bool {
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        return ((try? handle.read(upToCount: 8000)) ?? Data()).contains(0)
    }

    static func fileText(root: String, path: String) -> String? {
        let full = (root as NSString).appendingPathComponent(path)
        guard let handle = FileHandle(forReadingAtPath: full) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: fileViewCap), !data.prefix(8000).contains(0) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Tree

    static func treePaths(root: String, isGit: Bool) -> [String] {
        if isGit {
            return Array(fields(run(["ls-files", "-z", "--cached", "--others", "--exclude-standard"], in: root).stdout)
                .prefix(treeLimit))
        }
        let skip: Set<String> = [".git", ".build", "node_modules", "DerivedData", "dist", "build", ".venv"]
        let base = URL(fileURLWithPath: root)
        guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var out: [String] = []
        let prefix = base.standardizedFileURL.path.count + 1
        while let url = walker.nextObject() as? URL, out.count < treeLimit {
            if skip.contains(url.lastPathComponent) { walker.skipDescendants(); continue }
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true { continue }
            out.append(String(url.standardizedFileURL.path.dropFirst(prefix)))
        }
        return out
    }

    static func buildTree(_ paths: [String]) -> [FileTreeNode] {
        final class Box { var files: [String] = []; var folders: [String: Box] = [:] }
        let top = Box()
        for path in paths {
            var box = top
            let parts = path.split(separator: "/").map(String.init)
            for part in parts.dropLast() {
                if box.folders[part] == nil { box.folders[part] = Box() }
                box = box.folders[part]!
            }
            if let last = parts.last { box.files.append(last) }
        }
        func nodes(_ box: Box, _ prefix: String) -> [FileTreeNode] {
            let folders = box.folders.keys.sorted().map { name -> FileTreeNode in
                let path = prefix.isEmpty ? name : prefix + "/" + name
                return FileTreeNode(path: path, name: name, isFolder: true, children: nodes(box.folders[name]!, path))
            }
            let files = box.files.sorted().map { name in
                FileTreeNode(path: prefix.isEmpty ? name : prefix + "/" + name, name: name, isFolder: false, children: nil)
            }
            return folders + files
        }
        return nodes(top, "")
    }

    // MARK: Writes

    static func saveUndo(root: String) -> String? {
        guard let sha = line(["stash", "create"], in: root) else { return nil }
        let ms = Int(Date().timeIntervalSince1970 * 1000)
        _ = write(["update-ref", "refs/bicycle/undo/\(ms)", sha], in: root)
        return sha
    }

    static func apply(_ patch: Data, flags: [String], root: String) -> String? {
        let check = write(["apply", "--check", "--recount"] + flags + ["-"], in: root, input: patch)
        guard check.ok else { return check.stderr.isEmpty ? "git apply --check failed" : check.stderr }
        let r = write(["apply", "--recount"] + flags + ["-"], in: root, input: patch)
        return r.ok ? nil : (r.stderr.isEmpty ? "git apply failed" : r.stderr)
    }
}

actor FolderWriteQueue {
    private static let registry = RegistryLock()
    static func shared(for root: String) -> FolderWriteQueue { registry.queue(root) }

    func perform<T: Sendable>(_ body: @Sendable () -> T) -> T { body() }

    private final class RegistryLock: @unchecked Sendable {
        private let lock = NSLock()
        private var queues: [String: FolderWriteQueue] = [:]
        func queue(_ root: String) -> FolderWriteQueue {
            lock.lock(); defer { lock.unlock() }
            if let q = queues[root] { return q }
            let q = FolderWriteQueue(); queues[root] = q; return q
        }
    }
}
