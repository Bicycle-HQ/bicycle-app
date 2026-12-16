import Foundation

/// Where the `claude` binary is looked for (the name is historical).
public enum SessionDiscovery {
    /// Skips `~/.superset/bin/claude`: it is a wrapper, not the CLI.
    public static var candidateBinaries: [String] {
        LoginShellPath.directories
            .filter { !$0.hasSuffix("/.superset/bin") }
            .map { $0 + "/claude" }
    }
}
