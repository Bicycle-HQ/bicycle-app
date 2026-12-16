import Base
import Foundation
import Synchronization
import KnowledgeBase
import Runtime
import Work

// `kb` and `git` are read from the board's folder, each cut to a fixed size so the quick answer stays fast.

extension AppModel {

    nonisolated static let quickSourceCap = 6_000

    func quickSourceText(_ source: String, boardID: UUID) -> String? {
        let folder = manager.boards.first(where: { $0.id == boardID })?.cwd
        switch source {
        case "kb":
            return Self.knowledgeBaseNotes(boardID: boardID, folder: folder)
        case "git":
            return folder.flatMap(Self.cachedGitSummary(folder:))
        case "source":
            return documentPassOne(boardID: boardID)
        case "graph":
            return folder.flatMap { CodebaseQuickSources.heldGraph(folder: $0, cap: Self.quickSourceCap) }
        case "docs":
            return folder.flatMap { CodebaseQuickSources.heldDocs(folder: $0, cap: Self.quickSourceCap) }
        default:
            return nil
        }
    }

    /// Earlier folders (board, worktree overlay, repository base) hide same-named documents and removed slugs in later ones.
    nonisolated static func knowledgeBaseNotes(boardID: UUID, folder: String?) -> String? {
        let folders = [SupportDirectories.boardsDirectory.appendingPathComponent(boardID.uuidString, isDirectory: true)]
            + (folder.map { VoicePipelineFactory.repoKnowledgeFolders(folder: $0) } ?? [])
        var text = ""
        var seen = Set<String>()
        func add(_ title: String, _ body: String) -> Bool {
            let body = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return true }
            text += (text.isEmpty ? "" : "\n\n") + "## " + title + "\n" + body
            return text.count < quickSourceCap
        }
        for base in folders {
            let overview = base.appendingPathComponent(ArchivistLayout.overviewFileName)
            guard !seen.contains(ArchivistLayout.overviewFileName),
                  let body = try? String(contentsOf: overview, encoding: .utf8) else { continue }
            seen.insert(ArchivistLayout.overviewFileName)
            if !add("Project overview", body) { break }
        }
        let sections: [(folder: String, title: String)] = [(ArchivistLayout.subsystemsFolder, "Subsystem"),
                                                           (ArchivistLayout.flowsFolder, "Flow")]
        outer: for section in sections {
            var hidden = Set<String>()
            for base in folders {
                let documents = base.appendingPathComponent(section.folder, isDirectory: true)
                let files = ((try? FileManager.default.contentsOfDirectory(at: documents,
                                                                           includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension == "md" }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
                for file in files {
                    let slug = file.deletingPathExtension().lastPathComponent
                    let key = section.folder + "/" + slug
                    guard !seen.contains(key), !hidden.contains(slug),
                          let body = try? String(contentsOf: file, encoding: .utf8) else { continue }
                    seen.insert(key)
                    if !add(section.title + " " + slug, body) { break outer }
                }
                if let removed = RepoOverlay.read(directory: base)?.removed {
                    hidden.formUnion(section.folder == ArchivistLayout.subsystemsFolder
                                     ? removed.subsystems : removed.flows)
                }
            }
        }
        guard !text.isEmpty else { return nil }
        let cut = text.count > quickSourceCap ? String(text.prefix(quickSourceCap)) + "\n…" : text
        return "KNOWLEDGE BASE (overview, subsystems, flows):\n" + cut
    }

    nonisolated private static let gitCache = Mutex<[String: (text: String?, at: Date, refreshing: Bool)]>([:])
    nonisolated static let gitCacheAge: TimeInterval = 30
    nonisolated static let gitTimeout: TimeInterval = 3

    /// Git never runs on the main actor: a stale or missing summary starts a background read and returns what is cached.
    static func cachedGitSummary(folder: String) -> String? {
        let now = Date()
        let (held, start) = gitCache.withLock { cache -> (String?, Bool) in
            let entry = cache[folder]
            let stale = entry.map { now.timeIntervalSince($0.at) > gitCacheAge } ?? true
            let start = stale && !(entry?.refreshing ?? false)
            if start { cache[folder] = (entry?.text, entry?.at ?? .distantPast, true) }
            return (entry?.text, start)
        }
        if start {
            Task.detached(priority: .utility) {
                let text = gitSummary(folder: folder)
                gitCache.withLock { $0[folder] = (text, Date(), false) }
            }
        }
        if held == nil { AppModel.trace("quick source git not read yet folder=\(folder)") }
        return held
    }

    /// Blocking: call off the main actor.
    nonisolated static func gitSummary(folder: String) -> String? {
        guard let log = git(["log", "--oneline", "-n", "15"], in: folder, cap: quickSourceCap / 2),
              !log.isEmpty else { return nil }
        let status = git(["status", "--short", "--branch", "--untracked-files=no"], in: folder,
                         cap: quickSourceCap / 2) ?? ""
        let text = "GIT (read for the quick answer):\nStatus:\n" + status + "\nRecent commits:\n" + log
        return text.count > quickSourceCap ? String(text.prefix(quickSourceCap)) + "\n…" : text
    }

    nonisolated static func git(_ args: [String], in folder: String, cap: Int) -> String? {
        guard let binary = ["/usr/bin/git", "/opt/homebrew/bin/git", "/usr/local/bin/git"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let stop = ProcessRunner.CancelToken()
        let lines = Mutex<(text: String, full: Bool)>(("", false))
        let output = try? ProcessRunner.run(
            binary: binary, args: args, idleTimeout: gitTimeout, readerGrace: 1, label: ProcessRunner.lookupLabel,
            currentDirectory: URL(fileURLWithPath: folder, isDirectory: true), cancellation: stop,
            onStdoutLine: { line in
                let full = lines.withLock { held -> Bool in
                    guard !held.full else { return true }
                    held.text += line + "\n"
                    if held.text.count >= cap { held.full = true }
                    return held.full
                }
                if full { stop.cancel() }
            })
        let read = lines.withLock { $0 }
        if read.full { return String(read.text.prefix(cap)) + "…" }
        guard let output, output.status == 0 else { return nil }
        return read.text.trimmingCharacters(in: .newlines)
    }
}
