import Base
import Foundation
import Runtime

extension StarterPills {

    /// Three pills for a board on `folder`, from a local look at it: no network, no model.
    /// `pullRequest` is a PR number the board already holds; nothing here asks a host for one.
    public static func suggest(folder: String?, pullRequest: Int? = nil) async -> [StarterPill] {
        guard let folder else { return pick(Facts()) }
        return pick(await facts(folder: folder, pullRequest: pullRequest))
    }

    static func facts(folder: String, pullRequest: Int?) async -> Facts {
        let url = URL(fileURLWithPath: folder, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        ) else { return Facts() }
        let identity = RepoIdentity.resolve(folder: folder)
        // A worktree is named after its main checkout, the folder the person knows.
        let checkout = identity.isGit ? URL(fileURLWithPath: identity.repoKey).deletingLastPathComponent() : url
        var facts = Facts(name: checkout.lastPathComponent)
        facts.pullRequest = pullRequest
        facts.isEmpty = entries.isEmpty
        let documents = entries.filter {
            documentExtensions.contains($0.pathExtension.lowercased())
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true
        }
        facts.mostlyDocuments = !documents.isEmpty && documents.count * 2 >= entries.count
        facts.hasTests = entries.contains { testFolders.contains($0.lastPathComponent.lowercased()) }
        guard identity.isGit else { return facts }

        async let status = BoardGit.git(["status", "--porcelain=v1", "--branch"], in: folder, timeout: 2)
        async let email = BoardGit.git(["config", "user.email"], in: folder, timeout: 2)
        async let log = BoardGit.git(["log", "-n", "300", "--format=%ae%x09%ct"], in: folder, timeout: 2)

        let statusLines = await status.map { $0.out.split(separator: "\n").map(String.init) } ?? []
        facts.uncommitted = statusLines.contains { !$0.hasPrefix("##") }
        if let head = statusLines.first, head.hasPrefix("## "), head.contains("[ahead "),
           let dots = head.range(of: "...") {
            facts.aheadBranch = String(head[head.index(head.startIndex, offsetBy: 3)..<dots.lowerBound])
        }

        let me = await email?.out.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let commits = await log.map { $0.out.split(separator: "\n") } ?? []
        let weekAgo = Date().timeIntervalSince1970 - 7 * 86_400
        var mine = 0
        for line in commits {
            let parts = line.split(separator: "\t")
            guard parts.count == 2 else { continue }
            if parts[0].lowercased() == me && !me.isEmpty {
                mine += 1
            } else if let time = TimeInterval(parts[1]), time >= weekAgo {
                facts.othersCommittedThisWeek = true
            }
        }
        // Someone else's history with almost none of the person's own commits in it.
        facts.newToUser = mine < 5 && commits.count > mine
        return facts
    }

    static let documentExtensions: Set<String> = ["pdf", "md", "markdown", "docx", "doc", "txt", "rtf", "pages"]
    static let testFolders: Set<String> = ["test", "tests", "spec", "specs", "__tests__"]
}
