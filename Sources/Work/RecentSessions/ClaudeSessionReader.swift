import Base
import Foundation

/// Sessions with an SDK entrypoint (`sdk-cli`, written by `claude -p`) are runs Canvas or a script
/// started, and are left out.
public struct ClaudeSessionReader: RecentSessionReader {
    public var root: URL
    /// `claude-code-sessions/<account>/<org>/local_<id>.json`, with the titles the desktop app shows.
    public var desktopRoot: URL

    public init(root: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.claude/projects", isDirectory: true),
                desktopRoot: URL = URL(fileURLWithPath: NSHomeDirectory()
                    + "/Library/Application Support/Claude/claude-code-sessions", isDirectory: true)) {
        self.root = root
        self.desktopRoot = desktopRoot
    }

    public var harness: HarnessID { .claude }
    public var agentName: String { "Claude Code" }

    static let scanLimit = 200
    static let headBytes = 256 * 1024
    static let titleTailBytes = 64 * 1024

    public func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        sessions(in: SessionFile.files(under: root, recursive: false).prefix(Self.scanLimit), limit: limit, keep: keep)
    }

    /// Reads only the folder's directories, so sessions elsewhere do not crowd it out; `keep` drops
    /// sibling folders a slug prefix takes in.
    public func recentSessions(inFolder folder: String, limit: Int,
                               keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        let slug = ClaudeHarness.projectSlug(folder)
        let dirs = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0 == slug || $0.hasPrefix(slug + "-") }
        let files = dirs.flatMap { name -> [(url: URL, modified: Date)] in
            let dir = root.appendingPathComponent(name, isDirectory: true).standardizedFileURL
            return SessionFile.files(under: dir, recursive: true)
                .filter { $0.url.deletingLastPathComponent().standardizedFileURL == dir }
        }
        .sorted { $0.modified > $1.modified }
        return sessions(in: files.prefix(Self.folderScanLimit), limit: limit, keep: keep)
    }

    static let folderScanLimit = 2000

    private func sessions(in files: ArraySlice<(url: URL, modified: Date)>, limit: Int,
                          keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        var found: [RecentAgentSession] = []
        let titles = desktopTitles()
        for file in files {
            guard found.count < limit else { break }
            guard let session = session(at: file.url, modified: file.modified, desktopTitles: titles),
                  keep(session) else { continue }
            found.append(session)
        }
        return found
    }

    /// The person knows a session by this name, which the transcript does not carry.
    func desktopTitles() -> [String: String] {
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: desktopRoot, includingPropertiesForKeys: nil) else { return [:] }
        var titles: [String: String] = [:]
        for case let url as URL in walk where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["cliSessionId"] as? String,
                  let title = object["title"] as? String, !title.isEmpty else { continue }
            titles[id] = title
        }
        return titles
    }

    func session(at url: URL, modified: Date, desktopTitles: [String: String] = [:]) -> RecentAgentSession? {
        let head = SessionFile.head(url, bytes: Self.headBytes)
        var cwd: String?
        var id: String?
        var firstPrompt: String?
        for line in head {
            if let entrypoint = line["entrypoint"] as? String, entrypoint.hasPrefix("sdk") { return nil }
            if cwd == nil, let value = line["cwd"] as? String { cwd = value }
            if id == nil, let value = line["sessionId"] as? String { id = value }
            if firstPrompt == nil, let turn = Self.turn(line), turn.role == .user { firstPrompt = turn.text }
        }
        guard let cwd, let firstPrompt, !RecentAgentSessions.isCanvasPrompt(firstPrompt) else { return nil }
        let end = SessionFile.lines(url, head: 0, tail: Self.titleTailBytes)
        // The newest title wins: Claude Code retitles as the session goes.
        let title = (Array((end.head + end.tail).reversed()) + Array(head.reversed())).lazy
            .compactMap { $0["type"] as? String == "ai-title" ? $0["aiTitle"] as? String : nil }.first
        let sessionID = id ?? url.deletingPathExtension().lastPathComponent
        return RecentAgentSession(harness: harness, id: sessionID, cwd: cwd,
                                  title: RecentAgentSessions.oneLine(desktopTitles[sessionID] ?? title ?? firstPrompt),
                                  lastActivity: modified, location: url)
    }

    public func session(id: String, cwd: String) -> RecentAgentSession? {
        let filed = root.appendingPathComponent(ClaudeHarness.projectSlug(cwd), isDirectory: true)
            .appendingPathComponent(id + ".jsonl")
        // A renamed folder leaves the file under its old slug.
        let url = FileManager.default.fileExists(atPath: filed.path) ? filed
            : SessionFile.file(under: root, endingWith: id + ".jsonl")
        return url.map { RecentAgentSessions.found(harness, id: id, cwd: cwd, at: $0) }
    }

    public func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript {
        SessionFile.transcript(session.location, whole: whole, turn: Self.turn, files: { line in
            Self.filesEdited(line).map { RecentAgentSessions.relative($0, to: session.cwd) }
        })
    }

    /// Tool results, slash-command echoes, reminders, side chains and compaction summaries are not
    /// turns.
    static func turn(_ line: SessionFile.Object) -> SessionTranscript.Turn? {
        guard let type = line["type"] as? String, type == "user" || type == "assistant",
              line["isSidechain"] as? Bool != true, line["isMeta"] as? Bool != true,
              line["isCompactSummary"] as? Bool != true,
              let message = line["message"] as? SessionFile.Object else { return nil }
        // The desktop app puts a `<system-reminder>` before the person's words in a worktree session.
        var content = message["content"]
        if type == "user", let blocks = content as? [SessionFile.Object] {
            content = blocks.filter { ($0["text"] as? String)?.hasPrefix("<system-reminder>") != true }
        }
        let text = SessionFile.text(of: content).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if type == "user" {
            guard !text.hasPrefix("<"), !text.hasPrefix("Caveat:"), !text.hasPrefix("[Request interrupted")
            else { return nil }
            return .init(role: .user, text: text)
        }
        return .init(role: .assistant, text: text)
    }

    static let editingTools: Set<String> = ["Edit", "MultiEdit", "Write", "NotebookEdit"]

    static func filesEdited(_ line: SessionFile.Object) -> [String] {
        guard line["type"] as? String == "assistant",
              let blocks = (line["message"] as? SessionFile.Object)?["content"] as? [SessionFile.Object]
        else { return [] }
        return blocks.compactMap { block in
            guard block["type"] as? String == "tool_use", let name = block["name"] as? String,
                  editingTools.contains(name), let input = block["input"] as? SessionFile.Object else { return nil }
            return (input["file_path"] ?? input["notebook_path"]) as? String
        }
    }
}
