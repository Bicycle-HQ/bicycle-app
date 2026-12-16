import Base
import Foundation

/// A Claude Code, Codex, OpenCode or Pi session the person ran outside Canvas, which a board can
/// resume.
public struct RecentAgentSession: Sendable, Hashable, Identifiable {
    public let harness: HarnessID
    public let id: String
    public let cwd: String
    public let title: String
    public let lastActivity: Date
    public let location: URL

    public init(harness: HarnessID, id: String, cwd: String, title: String, lastActivity: Date, location: URL) {
        self.harness = harness
        self.id = id
        self.cwd = cwd
        self.title = title
        self.lastActivity = lastActivity
        self.location = location
    }
}

/// Tool calls, tool output and injected context are left out.
public struct SessionTranscript: Sendable, Equatable {
    public struct Turn: Sendable, Equatable {
        public enum Role: String, Sendable { case user, assistant }
        public let role: Role
        public let text: String

        public init(role: Role, text: String) {
            self.role = role
            self.text = text
        }
    }

    public var turns: [Turn]
    public var skipsMiddle: Bool
    public var filesTouched: [String]

    public init(turns: [Turn] = [], skipsMiddle: Bool = false, filesTouched: [String] = []) {
        self.turns = turns
        self.skipsMiddle = skipsMiddle
        self.filesTouched = filesTouched
    }
}

extension RecentSessionReader {
    public func recentSessions(inFolder folder: String, limit: Int,
                               keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        recentSessions(limit: limit, keep: keep)
    }
}

public protocol RecentSessionReader: Sendable {
    var harness: HarnessID { get }
    var agentName: String { get }
    /// Never returns sessions Canvas itself ran. Blocking: reads files.
    func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession]
    /// A reader that files sessions by folder, or can look further back, finds more than the newest few
    /// across folders.
    func recentSessions(inFolder folder: String, limit: Int,
                        keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession]
    /// Blocking: reads files.
    func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript
    /// Found whatever its first request was; its title is left empty. Blocking: reads files.
    func session(id: String, cwd: String) -> RecentAgentSession?
}

extension RecentSessionReader {
    public func transcript(of session: RecentAgentSession) -> SessionTranscript {
        transcript(of: session, whole: false)
    }
}

public enum RecentAgentSessions {
    public static let readers: [any RecentSessionReader] = [
        ClaudeSessionReader(), CodexSessionReader(), OpenCodeSessionReader(), PiSessionReader(),
    ]

    public static func reader(for harness: HarnessID) -> (any RecentSessionReader)? {
        readers.first { $0.harness == harness }
    }

    public static func newest(_ count: Int, harnesses: Set<HarnessID>,
                              readers: [any RecentSessionReader] = readers) -> [RecentAgentSession] {
        newest(count, from: newestPerHarness(count, harnesses: harnesses, readers: readers))
    }

    /// With `folder`, only sessions in it or a folder inside it (a worktree under `.claude/worktrees`).
    /// Every harness asked for gets an entry. Blocking.
    public static func newestPerHarness(_ count: Int, harnesses: Set<HarnessID>, inFolder folder: String? = nil,
                                        readers: [any RecentSessionReader] = readers)
        -> [HarnessID: [RecentAgentSession]] {
        let wanted = folder.map(standardized)
        let keep: (RecentAgentSession) -> Bool = { session in
            (wanted.map { isInside(standardized(session.cwd), $0) } ?? true) && folderExists(session.cwd)
        }
        var found: [HarnessID: [RecentAgentSession]] = [:]
        for reader in readers where harnesses.contains(reader.harness) {
            found[reader.harness] = folder.map { reader.recentSessions(inFolder: $0, limit: count, keep: keep) }
                ?? reader.recentSessions(limit: count, keep: keep)
        }
        return found
    }

    public static func newest(_ count: Int, from perHarness: [HarnessID: [RecentAgentSession]])
        -> [RecentAgentSession] {
        perHarness.values.flatMap { $0 }
            .sorted { $0.lastActivity > $1.lastActivity }
            .prefix(count).map { $0 }
    }

    /// The later of the file's and its write-ahead log's modification dates (OpenCode's database).
    /// Blocking.
    public static func modified(_ location: URL) -> Date? {
        [location, URL(fileURLWithPath: location.path + "-wal")].compactMap {
            try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }.max()
    }

    static func found(_ harness: HarnessID, id: String, cwd: String, at location: URL) -> RecentAgentSession {
        RecentAgentSession(harness: harness, id: id, cwd: cwd, title: "",
                           lastActivity: modified(location) ?? .distantPast, location: location)
    }

    static func standardized(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    static func isInside(_ path: String, _ folder: String) -> Bool {
        path == folder || path.hasPrefix(folder.hasSuffix("/") ? folder : folder + "/")
    }

    static func folderExists(_ path: String) -> Bool {
        SpawnLog.folderCheck(requester: "recent-sessions", path: path)
        var isDirectory: ObjCBool = false
        return !path.isEmpty && FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Canvas's runs open with the resident agent, knowledge base manager or knowledge base run roles;
    /// older sessions may open with the module note prompt.
    static func isCanvasPrompt(_ text: String) -> Bool {
        canvasOpenings.contains { text.hasPrefix($0) }
    }

    static let moduleNoteOpening = "You are writing one entry of the knowledge base behind a con"

    static let canvasOpenings = ([LookupRunner.roleStatement, ArchivistPrompt.overview]
        + KnowledgeBasePrompt.openings).map { String($0.prefix(60)) } + [moduleNoteOpening]

    static func oneLine(_ text: String, limit: Int = 80) -> String {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return flat.count > limit ? String(flat.prefix(limit - 1)) + "…" : flat
    }

    // MARK: - What the board is given

    /// Characters.
    public static let maxDocumentCharacters = 60_000
    static let maxTurnCharacters = 4_000

    /// Over `maxDocumentCharacters` the first request is kept, then the newest turns that fit.
    public static func markdown(_ transcript: SessionTranscript, of session: RecentAgentSession,
                                agentName: String) -> String {
        var header = "# \(session.title)\n\n\(agentName) session \(session.id), in \(session.cwd), "
            + "last active \(stamp(session.lastActivity)).\n"
        if !transcript.filesTouched.isEmpty {
            header += "\nFiles it changed: " + transcript.filesTouched.prefix(40).joined(separator: ", ") + "\n"
        }
        func block(_ turn: SessionTranscript.Turn) -> String {
            let who = turn.role == .user ? "User" : agentName
            return "\n**\(who):** " + clipped(turn.text, maxTurnCharacters) + "\n"
        }
        let blocks = transcript.turns.map(block)
        guard let first = blocks.first else { return header }
        var budget = maxDocumentCharacters - header.count - first.count
        var kept: [String] = []
        for text in blocks.dropFirst().reversed() {
            guard budget >= text.count else { break }
            budget -= text.count
            kept.insert(text, at: 0)
        }
        let dropped = blocks.count - 1 - kept.count > 0 || transcript.skipsMiddle
        return header + first + (dropped ? "\n*(earlier turns left out)*\n" : "") + kept.joined()
    }

    /// Plain extraction, no model call.
    public static func digest(_ transcript: SessionTranscript, of session: RecentAgentSession,
                              agentName: String) -> String {
        var lines = ["This board continues the person's \(agentName) session \"\(session.title)\" in "
            + "\(session.cwd), last active \(stamp(session.lastActivity)). Its agent resumes that same session."]
        let recent = transcript.turns.suffix(6)
        if let ask = transcript.turns.first(where: { $0.role == .user }), !recent.contains(ask) {
            lines.append("It began with the request: " + clipped(ask.text, 500))
        }
        if !recent.isEmpty {
            lines.append("Where it stopped, oldest first:")
            for turn in recent {
                lines.append((turn.role == .user ? "- User: " : "- \(agentName): ") + clipped(turn.text, 600))
            }
        }
        if !transcript.filesTouched.isEmpty {
            lines.append("Files it changed: " + transcript.filesTouched.suffix(12).joined(separator: ", "))
        }
        return lines.joined(separator: "\n")
    }

    static func clipped(_ text: String, _ limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > limit ? String(trimmed.prefix(limit)) + " […]" : trimmed
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func relative(_ path: String, to cwd: String) -> String {
        let base = cwd.hasSuffix("/") ? cwd : cwd + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : path
    }
}

/// Read up front so the board can be created without reading files on the main actor.
public struct ResumedSession: Sendable {
    public let session: RecentAgentSession
    public let transcript: SessionTranscript
    public let agentName: String

    /// Blocking: reads files.
    public static func read(_ session: RecentAgentSession) -> ResumedSession {
        let reader = RecentAgentSessions.reader(for: session.harness)
        return ResumedSession(session: session, transcript: reader?.transcript(of: session) ?? SessionTranscript(),
                              agentName: reader?.agentName ?? session.harness.rawValue)
    }

    public var markdown: String { RecentAgentSessions.markdown(transcript, of: session, agentName: agentName) }
    public var digest: String { RecentAgentSessions.digest(transcript, of: session, agentName: agentName) }

    /// Empty when the session has no turns.
    public var lastTurnBlocks: [EditableBlock] {
        let turns = transcript.turns
        guard let lastUser = turns.lastIndex(where: { $0.role == .user }) else { return [] }
        let reply = turns[(lastUser + 1)...].filter { $0.role == .assistant }.map(\.text).joined(separator: "\n\n")
        var blocks = [EditableBlock(id: EditableBlock.newID(), kind: .heading, markdown: "## You asked")]
        blocks += Self.paragraphs(turns[lastUser].text)
        if !reply.isEmpty {
            blocks.append(EditableBlock(id: EditableBlock.newID(), kind: .heading, markdown: "## \(agentName) replied"))
            blocks += Self.paragraphs(reply)
        }
        return blocks
    }

    static func paragraphs(_ text: String, limit: Int = 6000) -> [EditableBlock] {
        let clipped = RecentAgentSessions.clipped(text, limit)
        return clipped.components(separatedBy: "\n")
            .split(whereSeparator: { $0.trimmingCharacters(in: .whitespaces).isEmpty })
            .map { lines in
                let markdown = lines.joined(separator: "\n")
                let first = markdown.trimmingCharacters(in: .whitespaces)
                let kind: EditableBlock.Kind = first.hasPrefix("#") ? .heading
                    : (first.hasPrefix("- ") || first.hasPrefix("* ") || first.first?.isNumber == true
                        && first.contains(". ")) ? .list : .paragraph
                return EditableBlock(id: EditableBlock.newID(), kind: kind, markdown: markdown)
            }
    }
}
