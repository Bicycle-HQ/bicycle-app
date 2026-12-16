import Base
import Foundation
import SQLite3

/// Child, archived and Canvas-started sessions are left out. The database is opened read-only.
public struct OpenCodeSessionReader: RecentSessionReader {
    public var database: URL

    public init(database: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.local/share/opencode/opencode.db")) {
        self.database = database
    }

    public var harness: HarnessID { .opencode }
    public var agentName: String { HarnessRoster.current.displayName(for: harness) }

    static let scanLimit = 200
    static let editingTools: Set<String> = ["edit", "write", "patch", "multiedit"]

    public func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        guard let db = open() else { return [] }
        defer { sqlite3_close(db) }
        let rows = query(db, """
            SELECT id, directory, title, time_updated FROM session
            WHERE parent_id IS NULL AND time_archived IS NULL
            ORDER BY time_updated DESC LIMIT \(Self.scanLimit)
            """)
        var found: [RecentAgentSession] = []
        for row in rows {
            guard found.count < limit else { break }
            guard let id = row[0], let cwd = row[1], let updated = row[3].flatMap(Double.init) else { continue }
            let firstPrompt = turns(db, sessionID: id).first { $0.role == .user }?.text
            guard let firstPrompt, !RecentAgentSessions.isCanvasPrompt(firstPrompt) else { continue }
            let title = (row[2]?.isEmpty == false ? row[2] : nil) ?? firstPrompt
            let session = RecentAgentSession(harness: harness, id: id, cwd: cwd,
                                             title: RecentAgentSessions.oneLine(title),
                                             lastActivity: Date(timeIntervalSince1970: updated / 1000),
                                             location: database)
            if keep(session) { found.append(session) }
        }
        return found
    }

    public func session(id: String, cwd: String) -> RecentAgentSession? {
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }
        guard !query(db, "SELECT id FROM session WHERE id = ?", bind: [id]).isEmpty else { return nil }
        return RecentAgentSessions.found(harness, id: id, cwd: cwd, at: database)
    }

    /// The database holds every turn, so `whole` changes nothing.
    public func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript {
        guard let db = open() else { return SessionTranscript() }
        defer { sqlite3_close(db) }
        var transcript = SessionTranscript(turns: turns(db, sessionID: session.id))
        for path in parts(db, sessionID: session.id).compactMap(\.editedFile) {
            SessionFile.note(RecentAgentSessions.relative(path, to: session.cwd), in: &transcript.filesTouched)
        }
        return transcript
    }

    // MARK: - Database

    private struct Part {
        let messageID: String
        let role: String
        let type: String
        let text: String?
        let tool: String?
        let filePath: String?
        let synthetic: Bool

        var editedFile: String? {
            guard type == "tool", let tool, OpenCodeSessionReader.editingTools.contains(tool) else { return nil }
            return filePath
        }
    }

    /// Synthetic parts are context OpenCode added, not the person's words.
    private func turns(_ db: OpaquePointer, sessionID: String) -> [SessionTranscript.Turn] {
        var turns: [SessionTranscript.Turn] = []
        var current: (id: String, role: String, text: [String])?
        func flush() {
            guard let current, current.role == "user" || current.role == "assistant" else { return }
            let text = current.text.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            turns.append(.init(role: current.role == "user" ? .user : .assistant, text: text))
        }
        for part in parts(db, sessionID: sessionID) {
            if current?.id != part.messageID {
                flush()
                current = (part.messageID, part.role, [])
            }
            if part.type == "text", !part.synthetic, let text = part.text { current?.text.append(text) }
        }
        flush()
        return turns
    }

    private func parts(_ db: OpaquePointer, sessionID: String) -> [Part] {
        query(db, """
            SELECT m.id, json_extract(m.data, '$.role'), json_extract(p.data, '$.type'),
                   json_extract(p.data, '$.text'), json_extract(p.data, '$.tool'),
                   json_extract(p.data, '$.state.input.filePath'), json_extract(p.data, '$.synthetic')
            FROM part p JOIN message m ON m.id = p.message_id
            WHERE p.session_id = ?
            ORDER BY m.time_created, m.id, p.id
            """, bind: [sessionID])
        .compactMap { row in
            guard let messageID = row[0], let role = row[1], let type = row[2] else { return nil }
            return Part(messageID: messageID, role: role, type: type, text: row[3], tool: row[4],
                        filePath: row[5], synthetic: row[6] == "1")
        }
    }

    private func open() -> OpaquePointer? {
        guard FileManager.default.fileExists(atPath: database.path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return nil
        }
        sqlite3_busy_timeout(db, 1000)
        return db
    }

    private func query(_ db: OpaquePointer, _ sql: String, bind: [String] = []) -> [[String?]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (index, value) in bind.enumerated() {
            sqlite3_bind_text(statement, Int32(index + 1), value, -1, transient)
        }
        var rows: [[String?]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let columns = sqlite3_column_count(statement)
            rows.append((0..<columns).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) }
            })
        }
        return rows
    }
}
