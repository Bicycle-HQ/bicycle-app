import Base
import Foundation

/// `codex exec` runs and subagent threads (an object for `source`) are runs Canvas or an agent started,
/// and are left out.
public struct CodexSessionReader: RecentSessionReader {
    public var home: URL

    public init(home: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.codex", isDirectory: true)) {
        self.home = home
    }

    public var harness: HarnessID { .codex }
    public var agentName: String { HarnessRoster.current.displayName(for: harness) }

    static let scanLimit = 200
    /// The first line holds the base instructions, often tens of kilobytes.
    static let headBytes = 512 * 1024

    public func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        recentSessions(limit: limit, scanning: Self.scanLimit, keep: keep)
    }

    /// Codex files sessions by date, not folder, so a folder's look goes further back.
    public func recentSessions(inFolder folder: String, limit: Int,
                               keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        recentSessions(limit: limit, scanning: Self.folderScanLimit, keep: keep)
    }

    static let folderScanLimit = 2000

    private func recentSessions(limit: Int, scanning scanLimit: Int,
                                keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        let files = SessionFile.files(under: home.appendingPathComponent("sessions", isDirectory: true),
                                      recursive: true)
        guard !files.isEmpty else { return [] }
        let names = threadNames()
        var found: [RecentAgentSession] = []
        for file in files.prefix(scanLimit) {
            guard found.count < limit else { break }
            guard let session = session(at: file.url, modified: file.modified, names: names),
                  keep(session) else { continue }
            found.append(session)
        }
        return found
    }

    func session(at url: URL, modified: Date, names: [String: String]) -> RecentAgentSession? {
        let head = SessionFile.head(url, bytes: Self.headBytes)
        guard let meta = head.first, meta["type"] as? String == "session_meta",
              let payload = meta["payload"] as? SessionFile.Object,
              let id = payload["id"] as? String, let cwd = payload["cwd"] as? String,
              payload["originator"] as? String != "codex_exec",
              let source = payload["source"] as? String, source != "exec" else { return nil }
        let firstPrompt = head.lazy.compactMap(Self.turn).first { $0.role == .user }?.text
        if let firstPrompt, RecentAgentSessions.isCanvasPrompt(firstPrompt) { return nil }
        guard let title = names[id] ?? firstPrompt else { return nil }
        return RecentAgentSession(harness: harness, id: id, cwd: cwd, title: RecentAgentSessions.oneLine(title),
                                  lastActivity: modified, location: url)
    }

    func threadNames() -> [String: String] {
        let index = home.appendingPathComponent("session_index.jsonl")
        var names: [String: String] = [:]
        for line in SessionFile.head(index, bytes: 8 * 1024 * 1024) {
            if let id = line["id"] as? String, let name = line["thread_name"] as? String, !name.isEmpty {
                names[id] = name
            }
        }
        return names
    }

    /// A rollout's name ends with its thread id.
    public func session(id: String, cwd: String) -> RecentAgentSession? {
        SessionFile.file(under: home.appendingPathComponent("sessions", isDirectory: true),
                         endingWith: "-" + id + ".jsonl")
            .map { RecentAgentSessions.found(harness, id: id, cwd: cwd, at: $0) }
    }

    public func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript {
        SessionFile.transcript(session.location, whole: whole, turn: Self.turn, files: { line in
            Self.filesPatched(line).map { RecentAgentSessions.relative($0, to: session.cwd) }
        })
    }

    /// Codex sends its context as user messages in angle-bracket tags; those are not turns.
    static func turn(_ line: SessionFile.Object) -> SessionTranscript.Turn? {
        guard line["type"] as? String == "response_item",
              let payload = line["payload"] as? SessionFile.Object, payload["type"] as? String == "message",
              let role = payload["role"] as? String else { return nil }
        let text = SessionFile.text(of: payload["content"], types: ["input_text", "output_text"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        switch role {
        case "user":
            guard !text.hasPrefix("<"), !text.hasPrefix("# AGENTS.md") else { return nil }
            return .init(role: .user, text: text)
        case "assistant":
            return .init(role: .assistant, text: text)
        default:
            return nil
        }
    }

    static func filesPatched(_ line: SessionFile.Object) -> [String] {
        guard line["type"] as? String == "response_item",
              let payload = line["payload"] as? SessionFile.Object,
              let kind = payload["type"] as? String, kind == "custom_tool_call" || kind == "function_call",
              let input = (payload["input"] ?? payload["arguments"]) as? String,
              input.contains("*** Begin Patch") else { return [] }
        return input.components(separatedBy: "\n").compactMap { raw in
            let row = raw.trimmingCharacters(in: .whitespaces)
            for marker in ["*** Update File: ", "*** Add File: "] where row.hasPrefix(marker) {
                return String(row.dropFirst(marker.count)).trimmingCharacters(in: CharacterSet(charactersIn: " \"\\"))
            }
            return nil
        }
    }
}
