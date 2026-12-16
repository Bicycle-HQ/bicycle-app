import Base
import Foundation
import Stage
import Work

/// px0 shows only uncommitted changes, so a run that made commits opens Bicycle's own Diff island.
extension AppModel {
    nonisolated static let runDiffCap = 400_000
    nonisolated static let runDiffUntrackedFiles = 20
    nonisolated static let runDiffUntrackedCharacters = 20_000

    /// False when there is no such run or it made no commits; the caller then opens px0.
    func openChangeDiff(boardID: UUID, runID: UUID? = nil) async -> Bool {
        guard let board = manager.boards.first(where: { $0.id == boardID }),
              let run = runID.flatMap({ board.changeRun($0) }) ?? board.latestChangeRun,
              let coordinator = canvasRegistry.coordinator(for: boardID) else { return false }
        let folder = board.cwd
        let (read, branch) = await Task.detached(priority: .userInitiated) {
            (Self.readRunDiff(run, folder: folder), BoardGit.branch(in: folder) ?? "HEAD")
        }.value
        let uncommitted = !read.uncommitted.isEmpty
        guard !read.commits.isEmpty else {
            Self.trace("diff open range=\(run.shortRange) commits=0 uncommitted=\(uncommitted ? "yes" : "no") via=px0")
            return false
        }
        let text = BoardChangeDiffIsland.text(run: run, branch: branch, commits: read.commits,
                                              committed: read.committed, uncommitted: read.uncommitted)
        let island = BoardChangeDiffIsland.islandID(run)
        let title = BoardChangeDiffIsland.title(run)
        if coordinator.document[island]?.island != nil {
            coordinator.updateDocument(islandID: island, journal: true, title: title) {
                $0.text = text
                $0.status = .complete
            }
        } else {
            let document = IslandDocument(text: text, status: .complete,
                                          source: .authored(jobID: run.runID, model: "run-diff"))
            let parent = coordinator.parentForNewWorkingIsland(clickedIslandID: nil).parent
            coordinator.mintIsland(id: island, type: "openui", title: title, document: document,
                                   parentIslandID: parent, cause: "run_diff")
        }
        _ = coordinator.showRequested(Address(surface: island))
        Self.trace("diff open range=\(run.shortRange) commits=\(read.commits.count)"
                   + " uncommitted=\(uncommitted ? "yes" : "no") via=diff island=\(island)")
        return true
    }

    func openRunDiff(runID: UUID, boardID: UUID) {
        Task { @MainActor in
            guard let board = manager.boards.first(where: { $0.id == boardID }) else { return }
            if !diffOpensInSidePanel(board), await openChangeDiff(boardID: boardID, runID: runID) { return }
            _ = await evidenceOpener.openCode(boardID: boardID, path: board.cwd, cwd: board.cwd)
        }
    }

    func diffOpensInSidePanel(_ board: Board) -> Bool {
        codeOpenTarget == .sidePanel && manager.hasFilesPanel(board)
    }

    /// Scope Last run when the newest change run made commits, else Unstaged.
    func openInSidePanel(boardID: UUID, path: String, lines: ClosedRange<Int>?) async -> Bool {
        guard let board = manager.boards.first(where: { $0.id == boardID }), manager.hasFilesPanel(board) else {
            return false
        }
        let folder = board.cwd
        let file = path
        let run = board.latestChangeRun
        let (root, runMadeCommits) = await Task.detached(priority: .userInitiated) {
            () -> (String, Bool) in
            let root = BoardFilesGit.toplevel(folder) ?? folder
            guard let run else { return (root, false) }
            if run.endSHA != nil { return (root, !run.commits.isEmpty || run.endSHA != run.startSHA) }
            let head = BoardGit.head(in: folder) ?? run.startSHA
            return (root, !BoardGit.commits(in: folder, from: run.startSHA, to: head).isEmpty)
        }.value
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        let realFolder = real(folder), realFile = real(file), realRoot = real(root)
        let files = BoardFilesRegistry.shared.model(for: boardID)
        if realFile == realFolder {
            files.scope = runMadeCommits ? .lastRun : .unstaged
            files.requestReveal(path: nil, lines: nil)
        } else {
            guard realFile.hasPrefix(realFolder + "/"), realFile.hasPrefix(realRoot + "/") else { return false }
            files.requestReveal(path: String(realFile.dropFirst(realRoot.count + 1)), lines: lines)
        }
        UserDefaults.standard.set(false, forKey: FilesPanelStorage.collapsedKey)
        Self.trace("side panel open path=\(realFile == realFolder ? "changes" : file)"
                   + " lines=\(lines.map { "\($0.lowerBound)-\($0.upperBound)" } ?? "none")")
        return true
    }

    func hasChangeRange(runID: UUID, boardID: UUID) -> Bool {
        manager.boards.first { $0.id == boardID }?.changeRun(runID) != nil
    }

    /// Shared by the Diff island and the files panel; uncommitted changes count while the run has no end SHA.
    nonisolated static func rangeSpec(for run: BoardChangeRun)
        -> (committed: String, againstWorkingTree: Bool, diffArgs: [String]) {
        let committed = "\(run.startSHA)..\(run.endSHA ?? "HEAD")"
        if let end = run.endSHA { return (committed, false, [run.startSHA, end]) }
        return (committed, true, [run.startSHA])
    }

    /// Commits are stored once the run ended and read live while it works.
    nonisolated static func readRunDiff(_ run: BoardChangeRun, folder: String) -> RunDiffRead {
        let spec = rangeSpec(for: run)
        let commits = run.endSHA == nil
            ? BoardGit.commits(in: folder, from: run.startSHA, to: BoardGit.head(in: folder) ?? run.startSHA)
            : run.commits
        let committed = commits.isEmpty ? ""
            : git(["diff", "--no-color", spec.committed], in: folder, cap: runDiffCap) ?? ""
        var uncommitted = git(["diff", "--no-color", "HEAD"], in: folder, cap: runDiffCap) ?? ""
        let untracked = (git(["ls-files", "--others", "--exclude-standard"], in: folder, cap: 100_000) ?? "")
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        for path in untracked.prefix(runDiffUntrackedFiles) {
            let url = URL(fileURLWithPath: folder).appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url), data.count <= runDiffUntrackedCharacters * 4,
                  let body = String(data: data, encoding: .utf8) else { continue }
            let lines = String(body.prefix(runDiffUntrackedCharacters))
                .replacingOccurrences(of: "\r\n", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: false)
            let shown = lines.last == "" ? lines.dropLast() : lines[...]
            uncommitted += "\ndiff --git a/\(path) b/\(path)\n--- /dev/null\n+++ b/\(path)\n"
                + "@@ -0,0 +1,\(shown.count) @@\n" + shown.map { "+" + $0 }.joined(separator: "\n")
        }
        return RunDiffRead(commits: commits, committed: committed, uncommitted: uncommitted)
    }
}

struct RunDiffRead: Sendable {
    var commits: [String]
    var committed: String
    var uncommitted: String
}
