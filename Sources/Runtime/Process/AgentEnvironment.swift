import Foundation

/// Adds the usual tool folders to a background agent's PATH so `rtk`, `superset` and `gh` are found.
public enum AgentEnvironment {
    public static func overrides() -> [String: String] {
        ["PATH": path()]
    }

    static func path() -> String {
        let base = (ProcessInfo.processInfo.environment["PATH"].map { $0 + ":" } ?? "") + LoginShellPath.pathValue
        var parts = base.split(separator: ":").map(String.init)
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for dir in [home + "/.local/bin", home + "/.superset/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        where !parts.contains(dir) && FileManager.default.fileExists(atPath: dir) {
            parts.append(dir)
        }
        return parts.joined(separator: ":")
    }
}
