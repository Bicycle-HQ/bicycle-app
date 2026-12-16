import Base
import Foundation

/// Blocking: call it off the main actor.
public enum CodebaseReader {

    /// `nil` when `folder` is not in a git repo.
    public static func read(folder: String, run: any CommandRunning = LiveCommandRunner()) -> CodebaseSource? {
        func git(_ args: [String]) -> String? {
            run.run("git", args, in: folder, idleTimeout: 3, cap: 2_000)?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        }
        guard let root = git(["rev-parse", "--show-toplevel"]) else { return nil }
        let branch = git(["rev-parse", "--abbrev-ref", "HEAD"])
        return CodebaseSource(root: root, branch: branch == "HEAD" ? nil : branch,
                              head: git(["rev-parse", "--short", "HEAD"]),
                              hasEntire: FileManager.default.fileExists(atPath: root + "/.entire"))
    }

    /// Also warms the `graph` and `docs` quick sources for the board's first pack turn.
    public static func refresh(board: UUID, folder: String, store: CodebaseSourceStore = .shared,
                               quickSourceCap: Int = 6_000) {
        Task.detached(priority: .utility) {
            let source = read(folder: folder)
            store.set(source, board: board)
            if source != nil {
                _ = CodebaseQuickSources.graph(folder: folder, cap: quickSourceCap)
                _ = CodebaseQuickSources.docs(folder: folder, cap: quickSourceCap)
            }
            Trace.line("codebase: board=\(board.uuidString.prefix(8)) root=\(source?.root ?? "none")"
                       + " entire=\(source?.hasEntire == true)")
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
