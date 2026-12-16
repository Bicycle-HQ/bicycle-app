import Base
import Foundation
import Work

// `swift run CanvasMac recent-sessions [<index> | <agent>]` and `recent-sessions chat <agent> <session id> [<cwd>]`. Read-only.
enum RecentSessionsCheck {
    static func run(arguments: [String]) -> Int32 {
        if arguments.first == "chat" { return chat(arguments: Array(arguments.dropFirst())) }
        let installed = Set(HarnessRegistry.current.ids.filter {
            HarnessRegistry.current.adapter(for: $0)?.executablePath() != nil
        })
        print("installed: \(installed.map(\.rawValue).sorted().joined(separator: ", "))")
        let started = Date()
        let sessions = RecentAgentSessions.newest(FirstBoardSessions.count, harnesses: installed)
        print(String(format: "read in %.2f s", Date().timeIntervalSince(started)))
        for (index, session) in sessions.enumerated() {
            print("\(index). \(session.harness.rawValue)  \(session.id)  \(session.cwd)  "
                  + "\(session.lastActivity.ISO8601Format())  \"\(session.title)\"")
        }
        // Each agent's own newest, so a reader the merge crowds out is seen too.
        for reader in RecentAgentSessions.readers where installed.contains(reader.harness) {
            let own = reader.recentSessions(limit: 2) { _ in true }
            print("  \(reader.agentName): " + (own.isEmpty ? "none" : own.map {
                "\($0.id) \($0.lastActivity.ISO8601Format()) \"\($0.title)\"" }.joined(separator: "; ")))
        }
        let argument = arguments.first ?? "0"
        let chosen = Int(argument).flatMap { sessions.indices.contains($0) ? sessions[$0] : nil }
            ?? RecentAgentSessions.reader(for: HarnessID(rawValue: argument))?
                .recentSessions(limit: 1) { _ in true }.first
        guard let chosen else { return sessions.isEmpty ? 1 : 0 }
        let readStarted = Date()
        let resumed = ResumedSession.read(chosen)
        print(String(format: "\ntranscript of %@: %d turns, %d files, middle skipped: %@, read in %.2f s",
                     chosen.id, resumed.transcript.turns.count, resumed.transcript.filesTouched.count,
                     resumed.transcript.skipsMiddle ? "yes" : "no", Date().timeIntervalSince(readStarted)))
        let markdown = resumed.markdown
        print("\n--- knowledge base document (\(markdown.count) chars) ---")
        print(markdown)
        print("\n--- voice digest (\(resumed.digest.count) chars) ---")
        print(resumed.digest)
        return 0
    }

    static func chat(arguments: [String]) -> Int32 {
        guard arguments.count >= 2, let reader = RecentAgentSessions.reader(for: HarnessID(rawValue: arguments[0]))
        else {
            print("usage: recent-sessions chat <agent> <session id> [<cwd>]")
            return 1
        }
        let id = arguments[1]
        let cwd = arguments.count > 2 ? arguments[2] : FileManager.default.currentDirectoryPath
        let started = Date()
        guard let session = reader.session(id: id, cwd: cwd) else {
            print("no \(reader.agentName) session \(id)")
            return 1
        }
        let turns = reader.transcript(of: session, whole: true).turns
        let head = reader.transcript(of: session).turns.count
        print(String(format: "found %@, read in %.2f s, modified %@", session.location.path,
                     Date().timeIntervalSince(started),
                     RecentAgentSessions.modified(session.location)?.ISO8601Format() ?? "unknown"))
        print("From your \(reader.agentName) session: \(turns.count) chat turns "
              + "(head and tail read: \(head))")
        for (label, turn) in [("first", turns.first), ("last", turns.last)] {
            guard let turn else { continue }
            print("\n\(label), \(turn.role.rawValue): " + String(turn.text.prefix(400)))
        }
        return 0
    }
}
