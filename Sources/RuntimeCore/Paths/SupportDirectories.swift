import Foundation

/// Canvas's own files under `~/.canvas-mac`, shared by more than one module.
public enum SupportDirectories {

    /// Test seam: redirects every path to a throwaway home.
    nonisolated(unsafe) public static var homeOverride: URL?

    public static var home: URL { homeOverride ?? URL(fileURLWithPath: NSHomeDirectory()) }

    /// Scenario-runner seam: keeps a run out of `~/.canvas-mac`. Set once, before anything reads a path.
    nonisolated(unsafe) public static var supportOverride: URL?

    public static var supportDirectory: URL {
        supportOverride ?? home.appendingPathComponent(".canvas-mac", isDirectory: true)
    }

    public static var boardsDirectory: URL {
        supportDirectory.appendingPathComponent("boards", isDirectory: true)
    }

    public static var reposDirectory: URL {
        supportDirectory.appendingPathComponent("repos", isDirectory: true)
    }

    /// Shared deck workspace, unless the board opened on a deck of its own.
    public static var slidesDirectory: URL {
        supportDirectory.appendingPathComponent("Slides", isDirectory: true)
    }

    public static var defaultWorkspaceDirectory: URL {
        supportDirectory.appendingPathComponent("workspace", isDirectory: true)
    }
}
