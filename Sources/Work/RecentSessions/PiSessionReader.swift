import Base
import Foundation

/// Pi does not mark print-mode runs, so a session whose first request is Canvas's own prompt is left
/// out.
public struct PiSessionReader: RecentSessionReader {
    public var root: URL

    public init(root: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.pi/agent/sessions", isDirectory: true)) {
        self.root = root
    }

    public var harness: HarnessID { .pi }
    public var agentName: String { HarnessRoster.current.displayName(for: harness) }

    static let scanLimit = 200
    static let headBytes = 256 * 1024

    public func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        var found: [RecentAgentSession] = []
        for file in SessionFile.files(under: root, recursive: false).prefix(Self.scanLimit) {
            guard found.count < limit else { break }
            guard let session = session(at: file.url, modified: file.modified), keep(session) else { continue }
            found.append(session)
        }
        return found
    }

    func session(at url: URL, modified: Date) -> RecentAgentSession? {
        let head = SessionFile.head(url, bytes: Self.headBytes)
        guard let header = head.first, header["type"] as? String == "session",
              let id = header["id"] as? String, let cwd = header["cwd"] as? String,
              let firstPrompt = head.lazy.compactMap(Self.turn).first(where: { $0.role == .user })?.text,
              !RecentAgentSessions.isCanvasPrompt(firstPrompt) else { return nil }
        return RecentAgentSession(harness: harness, id: id, cwd: cwd,
                                  title: RecentAgentSessions.oneLine(firstPrompt),
                                  lastActivity: modified, location: url)
    }

    /// A session's file name ends with its id.
    public func session(id: String, cwd: String) -> RecentAgentSession? {
        SessionFile.file(under: root, endingWith: "_" + id + ".jsonl")
            .map { RecentAgentSessions.found(harness, id: id, cwd: cwd, at: $0) }
    }

    public func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript {
        SessionFile.transcript(session.location, whole: whole, turn: Self.turn, files: { line in
            Self.filesEdited(line).map { RecentAgentSessions.relative($0, to: session.cwd) }
        })
    }

    static func turn(_ line: SessionFile.Object) -> SessionTranscript.Turn? {
        guard line["type"] as? String == "message", let message = line["message"] as? SessionFile.Object,
              let role = message["role"] as? String, role == "user" || role == "assistant" else { return nil }
        let text = SessionFile.text(of: message["content"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        // Pi sends a skill the person invoked as a user message in a tag.
        if role == "user" { return text.hasPrefix("<") ? nil : .init(role: .user, text: text) }
        return .init(role: .assistant, text: text)
    }

    static func filesEdited(_ line: SessionFile.Object) -> [String] {
        guard line["type"] as? String == "message", let message = line["message"] as? SessionFile.Object,
              message["role"] as? String == "assistant",
              let blocks = message["content"] as? [SessionFile.Object] else { return [] }
        return blocks.compactMap { block in
            guard block["type"] as? String == "toolCall", let name = block["name"] as? String,
                  name == "edit" || name == "write",
                  let arguments = block["arguments"] as? SessionFile.Object else { return nil }
            return arguments["path"] as? String
        }
    }
}
