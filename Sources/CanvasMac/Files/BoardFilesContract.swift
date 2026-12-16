import AppKit
import Base
import Foundation
import Observation
import Work

// Views read only what is declared here.

enum FilesScope: String, CaseIterable, Identifiable, Sendable {
    case unstaged, staged, lastCommit, branch, lastRun
    var id: String { rawValue }
    var title: String {
        switch self {
        case .unstaged: "Unstaged"
        case .staged: "Staged"
        case .lastCommit: "Last commit"
        case .branch: "Branch"
        case .lastRun: "Last run"
        }
    }
    var isWritable: Bool { self == .unstaged || self == .staged }
}

enum FileChangeStatus: String, Sendable { case added, modified, deleted, renamed, untracked, binary
    var letter: String {
        switch self {
        case .added: "A"
        case .untracked: "U"
        case .modified: "M"
        case .deleted: "D"
        case .renamed: "R"
        case .binary: "B"
        }
    }
}

struct FileChange: Identifiable, Hashable, Sendable {
    var path: String
    var oldPath: String?
    var status: FileChangeStatus
    var added: Int
    var removed: Int
    var isGenerated: Bool
    var id: String { path }
    /// Files Canvas or a coding agent writes for itself (its ignore file,
    /// decision log, agent settings and hooks), not the project's own work.
    /// Shown in their own collapsed group so they do not crowd the list.
    var isTooling: Bool {
        Self.toolingFiles.contains(path) || Self.toolingFolders.contains { path.hasPrefix($0) }
    }
    static let toolingFiles: Set<String> = [".canvasignore"]
    static let toolingFolders = [".bicycle/", ".claude/", ".codex/", ".entire/", ".tine/", ".cursor/"]
    var name: String { (path as NSString).lastPathComponent }
    var folder: String { (path as NSString).deletingLastPathComponent }
}

enum DiffLineKind: Sendable { case context, added, removed, noNewline }

struct DiffLine: Identifiable, Hashable, Sendable {
    var id: Int
    var kind: DiffLineKind
    var oldNumber: Int?
    var newNumber: Int?
    var text: String
}

struct DiffHunkView: Identifiable, Hashable, Sendable {
    var id: Int
    var header: String
    var oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    var lines: [DiffLine]
}

struct FileDiff: Hashable, Sendable {
    var path: String
    var hunks: [DiffHunkView]
    var isLarge: Bool
    var isBinary: Bool
}

struct ReviewComment: Identifiable, Hashable, Sendable {
    var id = UUID()
    var path: String
    var line: Int
    var isOldSide: Bool
    var excerpt: String
    var text: String
    var isStale = false
}

struct FileTreeNode: Identifiable, Hashable, Sendable {
    var path: String
    var name: String
    var isFolder: Bool
    var children: [FileTreeNode]?
    var id: String { path }
}

enum FilesPanelState: Equatable, Sendable { case noFolder, notGit, ready }

struct FilesReveal: Equatable {
    let id: Int
    /// Relative to the git top level; nil shows the Changes tab.
    let path: String?
    let lines: ClosedRange<Int>?
}

/// Main actor; every git call runs detached.
@MainActor @Observable
final class BoardFilesModel {
    let boardID: UUID
    private(set) var folder: String?

    var scope: FilesScope = .unstaged { didSet { if scope != oldValue { refresh() } } }
    private(set) var state: FilesPanelState = .noFolder
    private(set) var changes: [FileChange] = []
    private(set) var baseLabel = ""
    private(set) var totals: (added: Int, removed: Int) = (0, 0)
    private(set) var diffs: [String: FileDiff] = [:]
    private(set) var tree: [FileTreeNode] = []
    private(set) var isRefreshing = false
    /// While a run is live, writes are off and the list is frozen until refresh.
    private(set) var isLive = false
    private(set) var pendingChangeCount = 0
    private(set) var writesBlockedReason: String?
    private(set) var lastError: String?
    var comments: [ReviewComment] = []
    private(set) var reveal: FilesReveal?
    @ObservationIgnored private var revealCount = 0

    init(boardID: UUID) { self.boardID = boardID }

    func requestReveal(path: String?, lines: ClosedRange<Int>?) {
        revealCount += 1
        reveal = FilesReveal(id: revealCount, path: path, lines: lines)
    }

    func finishReveal(_ id: Int) {
        if reveal?.id == id { reveal = nil }
    }

    // MARK: Data-layer state (not part of the view contract)

    var changeRun: BoardChangeRun? {
        didSet { if changeRun != oldValue, scope == .lastRun { refresh() } }
    }
    @ObservationIgnored private var root: String?
    @ObservationIgnored private var visible = false
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var debounce: Task<Void, Never>?
    @ObservationIgnored private var inFlight = false
    @ObservationIgnored private var queued = false
    @ObservationIgnored private var forceNext = false
    @ObservationIgnored private var range: BoardFilesGit.Range?
    @ObservationIgnored private var raw: [String: ParsedFileDiff] = [:]
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var undoSHAs: [String] = []
    @ObservationIgnored private var generation = 0

    func attach(folder: String?, liveRun: Bool, run: BoardChangeRun?) {
        changeRun = run
        attach(folder: folder, liveRun: liveRun)
    }


    func attach(folder: String?, liveRun: Bool) {
        let folderChanged = folder != self.folder
        let wasLive = isLive
        self.folder = folder
        isLive = liveRun
        if folderChanged {
            generation += 1
            root = nil; range = nil
            changes = []; diffs = [:]; raw = [:]; tree = []; totals = (0, 0); baseLabel = ""
            pendingChangeCount = 0; undoSHAs = []; canUndoRevert = false; lastError = nil
            state = folder == nil ? .noFolder : state
            stopWatching()
            if visible { startWatching(); refresh() }
        } else if wasLive && !liveRun && visible {
            refresh()
        }
        updateWriteGate()
    }

    func setVisible(_ visible: Bool) {
        guard visible != self.visible else { return }
        self.visible = visible
        if visible { startWatching(); refresh() } else { stopWatching() }
    }

    /// Applies even while a run is live.
    func refresh() { schedule(force: true) }

    func loadDiff(_ path: String) {
        guard diffs[path] == nil, !loading.contains(path), let root, let range,
              let change = changes.first(where: { $0.path == path }) else { return }
        loading.insert(path)
        let gen = generation
        Task {
            let parsed = await Task.detached { BoardFilesGit.fileDiff(root: root, range: range, change: change) }.value
            self.loading.remove(path)
            guard gen == self.generation, let parsed else { return }
            self.raw[path] = parsed
            self.diffs[path] = parsed.diff
            self.markStale(path: path)
        }
    }

    func fileText(_ path: String) async -> String? {
        guard let base = root ?? folder else { return nil }
        return await Task.detached { BoardFilesGit.fileText(root: base, path: path) }.value
    }

    func stage(_ path: String?) async {
        let paths = path.map { [$0] } ?? ["."]
        await write { root in BoardFilesGit.write(["add", "-A", "--"] + paths, in: root).errorText }
    }

    func unstage(_ path: String?) async {
        let paths = path.map { [$0] } ?? ["."]
        await write { root in BoardFilesGit.write(["restore", "--staged", "--"] + paths, in: root).errorText }
    }

    func revert(_ path: String?) async {
        let targets = path.map { p in changes.filter { $0.path == p } } ?? changes
        let untracked = targets.filter { untrackedPaths.contains($0.path) }
        let tracked = targets.filter { t in !untracked.contains(where: { $0.path == t.path }) }
        var trackedPaths: [String] = []
        for change in tracked {
            if let old = change.oldPath { trackedPaths.append(old) }
            trackedPaths.append(change.path)
        }
        if path == nil, !tracked.isEmpty { trackedPaths = ["."] }
        let trackedArgs = trackedPaths
        let saved = Box<String?>(nil)
        await write(refreshAfter: false) { root in
            guard !trackedArgs.isEmpty else { return nil }
            let sha = BoardFilesGit.saveUndo(root: root)
            let r = BoardFilesGit.write(["restore", "--source=HEAD", "--staged", "--worktree", "--"] + trackedArgs, in: root)
            if r.ok { saved.value = sha }
            return r.errorText
        }
        if let saved = saved.value { undoSHAs.append(saved); canUndoRevert = true }
        if let root, !untracked.isEmpty {
            let urls = untracked.map { URL(fileURLWithPath: root).appendingPathComponent($0.path) }
            do { _ = try await NSWorkspace.shared.recycle(urls) } catch { lastError = error.localizedDescription }
        }
        schedule(force: true)
    }

    func stageHunk(_ path: String, hunk: Int) async {
        await applyHunk(path, hunk: hunk, diffArgs: [], flags: ["--cached"])
    }

    func unstageHunk(_ path: String, hunk: Int) async {
        await applyHunk(path, hunk: hunk, diffArgs: ["--cached"], flags: ["--cached", "-R"])
    }

    func revertHunk(_ path: String, hunk: Int) async {
        guard let root else { return }
        let sha = await FolderWriteQueue.shared(for: root).perform { BoardFilesGit.saveUndo(root: root) }
        let before = lastError
        await applyHunk(path, hunk: hunk, diffArgs: [], flags: ["-R"])
        if lastError == before, let sha { undoSHAs.append(sha); canUndoRevert = true }
    }

    func undoLastRevert() async -> Bool {
        guard let sha = undoSHAs.last else { return false }
        let ok = Box(false)
        await write { root in
            let r = BoardFilesGit.write(["stash", "apply", sha], in: root)
            ok.value = r.ok
            return r.errorText
        }
        if ok.value { undoSHAs.removeLast(); canUndoRevert = !undoSHAs.isEmpty }
        return ok.value
    }
    private(set) var canUndoRevert = false

    func reviewMessage() -> String {
        guard !comments.isEmpty else { return "" }
        var out = "Review comments on the changes:\n"
        for c in comments {
            out += "\n\(c.path):\(c.line)\(c.isOldSide ? " (old)" : "") — \(c.text)"
            if c.isStale { out += " (stale: this code has changed since the comment)" }
            if !c.excerpt.isEmpty { out += "\n```\n\(c.excerpt)\n```" }
            out += "\n"
        }
        return out
    }

    // MARK: Private

    private func schedule(force: Bool) {
        guard folder != nil else { state = .noFolder; return }
        forceNext = forceNext || force
        debounce?.cancel()
        debounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.runRefresh()
        }
    }

    private func runRefresh() {
        if inFlight { queued = true; return }
        guard let folder else { return }
        inFlight = true
        isRefreshing = true
        let force = forceNext
        forceNext = false
        let scope = self.scope
        let run = changeRun
        let gen = generation
        let wantTree = tree.isEmpty
        Task {
            let result = await Task.detached { () -> Loaded in
                guard let root = BoardFilesGit.toplevel(folder) else {
                    return Loaded(root: folder, isGit: false, range: nil, list: nil,
                                  tree: wantTree ? BoardFilesGit.buildTree(BoardFilesGit.treePaths(root: folder, isGit: false)) : nil,
                                  busy: nil)
                }
                let range = BoardFilesGit.range(for: scope, root: root, run: run)
                let list = range.map { BoardFilesGit.list(root: root, range: $0) }
                let tree = wantTree ? BoardFilesGit.buildTree(BoardFilesGit.treePaths(root: root, isGit: true)) : nil
                var busy: String?
                if case let .busy(marker) = GitSettle.state(worktree: URL(fileURLWithPath: root)) { busy = marker }
                return Loaded(root: root, isGit: true, range: range, list: list, tree: tree, busy: busy)
            }.value
            self.inFlight = false
            self.isRefreshing = false
            if gen == self.generation, scope == self.scope { self.apply(result, force: force) }
            if self.queued || scope != self.scope { self.queued = false; self.runRefresh() }
        }
    }

    private struct Loaded: Sendable {
        var root: String
        var isGit: Bool
        var range: BoardFilesGit.Range?
        var list: BoardFilesGit.ListRead?
        var tree: [FileTreeNode]?
        var busy: String?
    }

    private func apply(_ result: Loaded, force: Bool) {
        let rootChanged = root != result.root
        root = result.root
        if let tree = result.tree { self.tree = tree }
        gitBusy = result.busy
        guard result.isGit else {
            state = .notGit; changes = []; totals = (0, 0); baseLabel = ""
            updateWriteGate(); return
        }
        state = .ready
        if rootChanged, visible { stopWatching(); startWatching() }
        guard let list = result.list else {
            changes = []; diffs = [:]; raw = [:]; totals = (0, 0)
            baseLabel = scope == .lastRun ? "No run in this board yet" : "No base for this scope"
            range = result.range
            updateWriteGate(); return
        }
        let old = Dictionary(changes.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let new = Dictionary(list.changes.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let differing = Set(new.keys.filter { old[$0] != new[$0] }).union(old.keys.filter { new[$0] == nil })
        if isLive && !force && !changes.isEmpty {
            pendingChangeCount = differing.count
            updateWriteGate(); return
        }
        let rangeChanged = range?.args != result.range?.args
        range = result.range
        changes = list.changes
        untrackedPaths = list.untracked
        baseLabel = list.label
        totals = list.changes.reduce((0, 0)) { ($0.0 + $1.added, $0.1 + $1.removed) }
        pendingChangeCount = 0
        lastError = nil
        let drop = rangeChanged ? Set(diffs.keys) : differing
        for path in drop { diffs[path] = nil; raw[path] = nil }
        for k in comments.indices where new[comments[k].path] == nil { comments[k].isStale = true }
        for path in drop where comments.contains(where: { $0.path == path }) { loadDiff(path) }
        if !drop.isEmpty, result.tree == nil, visible { tree = [] ; refreshTreeLater() }
        updateWriteGate()
    }

    @ObservationIgnored private var gitBusy: String?

    private func refreshTreeLater() {
        guard let root else { return }
        let isGit = state == .ready
        let gen = generation
        Task {
            let built = await Task.detached { BoardFilesGit.buildTree(BoardFilesGit.treePaths(root: root, isGit: isGit)) }.value
            if gen == self.generation { self.tree = built }
        }
    }

    private func updateWriteGate() {
        if folder == nil { writesBlockedReason = "This board has no folder" }
        else if state != .ready { writesBlockedReason = "Not a git repository" }
        else if isLive { writesBlockedReason = "A run is working in this folder" }
        else if !scope.isWritable { writesBlockedReason = "\(scope.title) is read-only" }
        else if let gitBusy { writesBlockedReason = "Git is busy (\(gitBusy))" }
        else { writesBlockedReason = nil }
    }

    private func markStale(path: String) {
        guard let diff = diffs[path] else { return }
        let text = diff.hunks.flatMap(\.lines).map(\.text).joined(separator: "\n")
        for k in comments.indices where comments[k].path == path {
            let excerpt = comments[k].excerpt.split(separator: "\n").map {
                // Excerpts may carry the +/-/space prefix; compare bodies.
                let s = String($0)
                return s.first.map { "+- ".contains($0) } == true ? String(s.dropFirst()) : s
            }.joined(separator: "\n")
            comments[k].isStale = !excerpt.isEmpty && !text.contains(excerpt)
        }
    }

    @ObservationIgnored private var untrackedPaths: Set<String> = []

    private func write(refreshAfter: Bool = true, _ body: @escaping @Sendable (String) -> String?) async {
        if let reason = writesBlockedReason, isLive || gitBusy != nil || state != .ready {
            lastError = reason; return
        }
        guard let root else { return }
        let error = await FolderWriteQueue.shared(for: root).perform { body(root) }
        if let error { lastError = error }
        if refreshAfter { schedule(force: true) }
    }

    /// Finds the hunk again by header and content and applies it alone as a byte-exact patch.
    private func applyHunk(_ path: String, hunk: Int, diffArgs: [String], flags: [String]) async {
        guard let cached = raw[path], hunk < cached.rawHunks.count,
              let change = changes.first(where: { $0.path == path }) else {
            lastError = "Hunk changed – refresh"; return
        }
        if change.status == .untracked { lastError = "Stage or revert the whole new file"; return }
        let wanted = cached.rawHunks[hunk]
        let paths = (change.oldPath.map { [$0] } ?? []) + [path]
        await write { root in
            let out = BoardFilesGit.run(["diff", "--no-color", "--no-ext-diff", "-M", "-U3"] + diffArgs + ["--"] + paths, in: root)
            guard let file = UnifiedDiffParser.parse(out.stdout).first(where: { $0.diff.path == path }),
                  let match = file.rawHunks.first(where: { $0 == wanted }) else {
                return "Hunk changed – refresh"
            }
            return BoardFilesGit.apply(file.header + match, flags: flags, root: root)
        }
    }

    private final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

    private func startWatching() {
        guard watcher == nil, let folder else { return }
        let gen = generation
        Task {
            let info = await Task.detached { () -> (String, String?, String?)? in
                let root = BoardFilesGit.toplevel(folder) ?? folder
                let dirs = BoardFilesGit.gitDirs(root)
                return (URL(fileURLWithPath: root).resolvingSymlinksInPath().path, dirs?.gitDir, dirs?.commonDir)
            }.value
            guard let info, gen == self.generation, self.visible, self.watcher == nil else { return }
            let w = FolderWatcher(folder: info.0, gitDir: info.1, commonDir: info.2) { [weak self] in
                Task { @MainActor in self?.schedule(force: false) }
            }
            w.start()
            self.watcher = w
        }
    }

    private func stopWatching() {
        watcher?.stop()
        watcher = nil
    }
}

private extension BoardFilesGit.Result {
    var errorText: String? {
        guard !ok else { return nil }
        let t = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "git exited with \(status)" : t
    }
}
