import Base
import Runtime
import KnowledgeBase
import Foundation

/// Which tool calls Canvas answers on the person's behalf. Narrower than `acceptEdits`: only edits inside the run's directory are auto-allowed.
public enum PermissionPolicy {

    public enum Verdict: Sendable, Equatable {
        case allow
        /// `nil` reason: the person's own policy asks, so no explanation is spoken.
        case ask(reason: String?)
    }

    static let editTools: Set<String> = ["Write", "Edit", "MultiEdit", "NotebookEdit"]

    /// Auto-allowed under `.confirmWrites` and `.agentDecides`; `Bash` can write, so it is not here.
    static let readOnlyTools: Set<String> = [
        "Read", "Grep", "Glob", "LS", "WebFetch", "WebSearch", "NotebookRead",
        // A bounded read-only pass; still surfaced under `.confirmEverything`.
        "ProjectMapRead",
    ]

    /// Completes "This would …, which can't be undone".
    static let outsideTreeReason = "write to a file outside this working tree"

    /// - Parameter editsGranted: the person accepted `setMode acceptEdits`; the CLI stops asking about in-tree edits.
    /// - Parameter connectedMCPServers: a configured MCP server's tools are allowed without asking, except under `.confirmEverything`.
    public static func decide(
        request: PermissionRequest,
        cwd: String,
        policy: DispatchPolicy,
        editsGranted: Bool = false,
        connectedMCPServers: [String] = []
    ) -> Verdict {
        let isEdit = Self.editTools.contains(request.toolName)
        let path = Self.path(in: request)
        let inTreeEdit = isEdit && path.map { Self.isInside($0, of: cwd) } == true

        // A spoken grant covers in-tree edits only.
        if editsGranted, inTreeEdit { return .allow }

        // No policy relaxes this: a write outside the tree is always asked, and never left to the classifier.
        if isEdit, let path, !Self.isInside(path, of: cwd) {
            return .ask(reason: Self.outsideTreeReason)
        }

        // Browser tools are allowed because their submit gate asks before a form is sent.
        let allowedByKind = Self.readOnlyTools.contains(request.toolName)
            || isConnectedMCPTool(request.toolName, servers: connectedMCPServers)
            || isBrowserTool(request.toolName)

        switch policy {
        case .confirmEverything:
            return .ask(reason: nil)
        case .confirmWrites:
            if allowedByKind { return .allow }
            return inTreeEdit ? .allow : .ask(reason: nil)
        case .agentDecides:
            if allowedByKind || inTreeEdit { return .allow }
            return .ask(reason: nil)
        }
    }

    // MARK: - MCP tools

    /// Claude Code replaces characters outside `[A-Za-z0-9_-]` in server names with `_`, so both sides are compared in that form.
    static func isConnectedMCPTool(_ toolName: String, servers: [String]) -> Bool {
        guard !servers.isEmpty, toolName.hasPrefix("mcp__") else { return false }
        let parts = toolName.dropFirst("mcp__".count).components(separatedBy: "__")
        guard parts.count >= 2, let server = parts.first, !server.isEmpty else { return false }
        return servers.contains { mcpToolPrefix($0) == server }
    }

    static func isBrowserTool(_ toolName: String) -> Bool {
        toolName.hasPrefix("mcp__" + BrowserToolsEndpoint.serverName + "__")
    }

    static func mcpToolPrefix(_ server: String) -> String {
        String(server.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
    }

    // MARK: - Paths

    /// `NotebookEdit` uses its own key.
    static func path(in request: PermissionRequest) -> String? {
        for key in ["file_path", "notebook_path"] {
            if let value = request.string(key), !value.isEmpty { return value }
        }
        return nil
    }

    /// Standardised so `..` cannot escape; the trailing separator stops `repo` matching `repo-secrets`.
    /// Symlinks are not resolved: the file may not exist yet, and strict errs towards asking.
    static func isInside(_ path: String, of directory: String) -> Bool {
        guard !directory.isEmpty else { return false }
        let target = URL(fileURLWithPath: path).standardizedFileURL.path
        var root = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL.path
        if !root.hasSuffix("/") { root += "/" }
        return target.hasPrefix(root)
    }
}
