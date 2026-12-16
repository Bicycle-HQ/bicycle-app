import Base
import Foundation

/// `CANVAS_PERMISSION_PROBE=1`: raises one synthetic question through the real broker, so every surface it should reach can be checked. No child process, no spend.
@MainActor
package enum PermissionProbe {
    /// Fits the whole question inside a 25-second traced launch.
    package static let lifetime: TimeInterval = 8

    package static func isRequested(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["CANVAS_PERMISSION_PROBE"] == "1"
    }

    /// `settle` and `lifetime` are the app's 3 s and 8 s; tests pass shorter ones.
    package static func raise(on manager: SessionManager,
                              settle: TimeInterval = 3,
                              lifetime: TimeInterval = PermissionProbe.lifetime) {
        Task { @MainActor [weak manager] in
            // The question is scoped to a session, so discovery must land first.
            try? await Task.sleep(for: .seconds(settle))
            guard let manager else { return }
            guard let board = manager.selectedBoard else {
                Trace.line("permission probe: no board selected — nothing to raise a question on")
                return
            }
            let source = PermissionBroker.Source(
                boardName: board.name, sessionID: board.sessionID, cwd: board.cwd,
                briefExcerpt: "permission surface probe", token: "probe-\(UUID().uuidString.prefix(8))")
            let request = PermissionRequest(
                requestID: "probe-\(UUID().uuidString.lowercased())",
                toolName: "Bash", displayName: "Bash",
                input: JSONObject(["command": "echo permission-surface-probe"]),
                description: "echo permission-surface-probe", suggestions: [], toolUseID: "probe")
            Trace.line("permission probe: raising one synthetic question on \(board.name)")
            // Answered on a timer: the broker's expiry would leave a denial in a feed for a run that does not exist.
            Task { @MainActor [weak manager] in
                try? await Task.sleep(for: .seconds(lifetime))
                manager?.permissions.answer(requestID: request.requestID, decision: .allow,
                                            via: "permission probe")
            }
            let decision = await manager.permissions.ask(request, from: source)
            Trace.line("permission probe: resolved as \(decision)")
        }
    }
}
