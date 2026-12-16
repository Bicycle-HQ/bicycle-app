import Foundation
import KnowledgeBase

/// A HEAD change refreshes only after HEAD and the index are still for `window`, never mid-operation.
/// Reads the worktree's own git dir, so a linked worktree is judged by its own HEAD and index.
public enum GitSettle {
    public enum State: Sendable, Equatable {
        case busy(String)
        case moving(since: Date)
        case settled
    }

    public static let window: TimeInterval = 60

    static let operationMarkers = ["rebase-merge", "rebase-apply", "MERGE_HEAD", "CHERRY_PICK_HEAD", "index.lock"]

    public struct FileSystem: Sendable {
        /// Nil for a folder that is not a git worktree.
        public var gitDirs: @Sendable (URL) -> (gitDir: URL, commonDir: URL)?
        public var exists: @Sendable (URL) -> Bool
        public var modified: @Sendable (URL) -> Date?
        public var contents: @Sendable (URL) -> String?

        public init(gitDirs: @escaping @Sendable (URL) -> (gitDir: URL, commonDir: URL)?,
                    exists: @escaping @Sendable (URL) -> Bool,
                    modified: @escaping @Sendable (URL) -> Date?,
                    contents: @escaping @Sendable (URL) -> String?) {
            self.gitDirs = gitDirs
            self.exists = exists
            self.modified = modified
            self.contents = contents
        }

        public static let live = FileSystem(
            gitDirs: { worktree in
                guard let lines = ProjectDocuments.git(["rev-parse", "--git-dir", "--git-common-dir"], root: worktree),
                      lines.count >= 2 else { return nil }
                func resolve(_ path: String) -> URL {
                    let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.hasPrefix("/") ? URL(fileURLWithPath: trimmed)
                        : worktree.appendingPathComponent(trimmed)
                }
                return (resolve(lines[0]), resolve(lines[1]))
            },
            exists: { FileManager.default.fileExists(atPath: $0.path) },
            modified: { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date },
            contents: { try? String(contentsOf: $0, encoding: .utf8) })
    }

    public static func state(worktree: URL, now: Date = Date(), fileSystem fs: FileSystem = .live) -> State {
        guard let (gitDir, commonDir) = fs.gitDirs(worktree) else { return .settled }
        for marker in operationMarkers where fs.exists(gitDir.appendingPathComponent(marker)) {
            return .busy(marker)
        }
        let head = gitDir.appendingPathComponent("HEAD")
        var changes = [fs.modified(head), fs.modified(gitDir.appendingPathComponent("index"))]
        // A commit or reset on the checked-out branch moves its ref file, not HEAD.
        if let text = fs.contents(head)?.trimmingCharacters(in: .whitespacesAndNewlines),
           text.hasPrefix("ref: ") {
            let ref = String(text.dropFirst(5))
            changes.append(fs.modified(gitDir.appendingPathComponent(ref)) ?? fs.modified(commonDir.appendingPathComponent(ref)))
        }
        guard let last = changes.compactMap({ $0 }).max() else { return .settled }
        return now.timeIntervalSince(last) < window ? .moving(since: last) : .settled
    }
}
