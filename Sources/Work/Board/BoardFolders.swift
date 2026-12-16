import Base
import Runtime
import Foundation
import Synchronization

public struct BoardFolder: Identifiable, Equatable, Sendable {
    /// Keyed by `RepoIdentity.folderKey`, so the sidebar and knowledge-base reuse agree on "the same folder".
    public let id: String
    public let path: String
    public let name: String
    /// Most recently active first.
    public let boards: [Board]
}

public enum BoardFolders {

    public static let noFolderName = "No folder"

    public static func group(_ boards: [Board]) -> [BoardFolder] {
        var order: [String] = []
        var grouped: [String: [Board]] = [:]
        for board in boards {
            let key = board.cwd.trimmingCharacters(in: .whitespaces).isEmpty
                ? "" : sidebarFolder(board.cwd)
            if grouped[key] == nil { order.append(key) }
            grouped[key, default: []].append(board)
        }
        return order
            .map { key in
                let sorted = grouped[key, default: []].sorted(by: newerFirst)
                let name = key.isEmpty ? noFolderName : (key as NSString).lastPathComponent
                return BoardFolder(id: key, path: key, name: name, boards: sorted)
            }
            .sorted { newerFirst($0.boards[0], $1.boards[0]) }
    }

    /// A linked worktree lists under its main checkout. Read from the `.git` file, not git, since the sidebar
    /// groups on every render; cached per folder.
    public static func sidebarFolder(_ cwd: String) -> String {
        let key = RepoIdentity.folderKey(cwd)
        if let known = mainCheckouts.withLock({ $0[key] }) { return known }
        let found = mainCheckout(ofWorktree: key) ?? key
        mainCheckouts.withLock { $0[key] = found }
        return found
    }

    static func mainCheckout(ofWorktree folder: String) -> String? {
        let dotGit = (folder as NSString).appendingPathComponent(".git")
        guard let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
              text.hasPrefix("gitdir:") else { return nil }
        let gitDir = text.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
        let absolute = gitDir.hasPrefix("/") ? gitDir : (folder as NSString).appendingPathComponent(gitDir)
        // <repo>/.git/worktrees/<name>: the main checkout is above `.git`.
        let worktrees = (absolute as NSString).deletingLastPathComponent
        guard (worktrees as NSString).lastPathComponent == "worktrees" else { return nil }
        let common = (worktrees as NSString).deletingLastPathComponent
        guard (common as NSString).lastPathComponent == ".git" else { return nil }
        return RepoIdentity.folderKey((common as NSString).deletingLastPathComponent)
    }

    private static let mainCheckouts = Mutex<[String: String]>([:])

    /// Removing only hides: a board created after the removal brings the folder back, activity does not.
    /// A hidden folder whose board is open stays listed.
    public static func visible(_ folders: [BoardFolder], hidden: [String: Date],
                               currentID: UUID?) -> [BoardFolder] {
        folders.filter { folder in
            guard let removedAt = hidden[folder.id] else { return true }
            if let currentID, folder.boards.contains(where: { $0.id == currentID }) { return true }
            return folder.boards.contains { $0.createdAt > removedAt }
        }
    }

    /// Ties fall to creation and then to id, so the order never flickers.
    private static func newerFirst(_ a: Board, _ b: Board) -> Bool {
        if a.lastActivity != b.lastActivity { return a.lastActivity > b.lastActivity }
        if a.createdAt != b.createdAt { return a.createdAt > b.createdAt }
        return a.id.uuidString < b.id.uuidString
    }

    public static func compactAge(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "now"
        case ..<3600: return "\(Int(seconds / 60))m"
        case ..<86_400: return "\(Int(seconds / 3600))h"
        case ..<(7 * 86_400): return "\(Int(seconds / 86_400))d"
        default: return date.formatted(.dateTime.month(.abbreviated).day())
        }
    }
}
