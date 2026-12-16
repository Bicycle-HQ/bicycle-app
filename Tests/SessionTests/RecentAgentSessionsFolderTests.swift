import Foundation
import Testing
@testable import Base
@testable import Work

// New Board's "Resume a chat" lists only the chats that worked in the
// board's folder.

private struct StubReader: RecentSessionReader {
    let harness: HarnessID
    let sessions: [RecentAgentSession]
    var agentName: String { harness.rawValue }

    func recentSessions(limit: Int, keep: (RecentAgentSession) -> Bool) -> [RecentAgentSession] {
        Array(sessions.filter(keep).prefix(limit))
    }
    func transcript(of session: RecentAgentSession, whole: Bool) -> SessionTranscript { SessionTranscript() }
    func session(id: String, cwd: String) -> RecentAgentSession? { nil }
}

struct RecentAgentSessionsFolderTests {
    private func folder(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("recent-folder-\(UUID().uuidString)/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.path
    }

    private func session(_ id: String, _ harness: HarnessID, in cwd: String, age: TimeInterval) -> RecentAgentSession {
        RecentAgentSession(harness: harness, id: id, cwd: cwd, title: id, lastActivity: Date(timeIntervalSinceNow: -age),
                           location: URL(fileURLWithPath: "/dev/null"))
    }

    @Test func keepsOnlyChatsInTheFolderPastNewerOnesElsewhere() throws {
        let here = try folder("here")
        let elsewhere = try folder("elsewhere")
        let readers: [any RecentSessionReader] = [
            StubReader(harness: .claude, sessions: [
                session("c-new-elsewhere", .claude, in: elsewhere, age: 1),
                session("c-here", .claude, in: here + "/", age: 5),
            ]),
            StubReader(harness: .codex, sessions: [session("x-here", .codex, in: here, age: 3)]),
        ]
        let found = RecentAgentSessions.newestPerHarness(1, harnesses: [.claude, .codex], inFolder: here,
                                                         readers: readers)
        #expect(found[.claude]?.map(\.id) == ["c-here"])
        #expect(found[.codex]?.map(\.id) == ["x-here"])
    }

    @Test func takesInChatsFromFoldersInsideButNotSiblings() throws {
        let here = try folder("app")
        let worktree = here + "/.claude/worktrees/fix"
        try FileManager.default.createDirectory(atPath: worktree, withIntermediateDirectories: true)
        let sibling = here + "-old"
        try FileManager.default.createDirectory(atPath: sibling, withIntermediateDirectories: true)
        let readers: [any RecentSessionReader] = [
            StubReader(harness: .claude, sessions: [
                session("worktree", .claude, in: worktree, age: 1),
                session("sibling", .claude, in: sibling, age: 2),
            ]),
        ]
        let found = RecentAgentSessions.newestPerHarness(5, harnesses: [.claude], inFolder: here, readers: readers)
        #expect(found[.claude]?.map(\.id) == ["worktree"])
    }

    @Test func aFolderWithNoChatsIsEmpty() throws {
        let here = try folder("empty")
        let readers: [any RecentSessionReader] = [
            StubReader(harness: .claude, sessions: [session("c", .claude, in: try folder("other"), age: 1)]),
        ]
        let found = RecentAgentSessions.newestPerHarness(5, harnesses: [.claude], inFolder: here, readers: readers)
        #expect(found[.claude] == [])
    }

    @Test func noFolderKeepsEveryChat() throws {
        let readers: [any RecentSessionReader] = [
            StubReader(harness: .claude, sessions: [
                session("a", .claude, in: try folder("a"), age: 1),
                session("b", .claude, in: try folder("b"), age: 2),
            ]),
        ]
        let found = RecentAgentSessions.newestPerHarness(5, harnesses: [.claude], readers: readers)
        #expect(found[.claude]?.map(\.id) == ["a", "b"])
    }
}

struct CanvasPromptTests {
    @Test func canvasOwnRunsAreNotTheirChats() {
        #expect(RecentAgentSessions.isCanvasPrompt(LookupRunner.roleStatement))
        #expect(RecentAgentSessions.isCanvasPrompt(
            "You are writing one entry of the knowledge base behind a conversational agent. The agent talks"))
        #expect(RecentAgentSessions.isCanvasPrompt(ArchivistPrompt.overview))
        #expect(!RecentAgentSessions.isCanvasPrompt("how do I delete all the app data?"))
    }
}

struct ClaudeTurnTests {
    @Test func aReminderBeforeTheirWordsKeepsTheirWords() {
        let line: SessionFile.Object = ["type": "user", "message": ["role": "user", "content": [
            ["type": "image"],
            ["type": "text", "text": "<system-reminder>\nYou are operating in a git worktree.</system-reminder>"],
            ["type": "text", "text": "why is text coming like this"],
        ]]]
        #expect(ClaudeSessionReader.turn(line)?.text == "why is text coming like this")
    }
}

struct LastTurnBlocksTests {
    private func resumed(_ turns: [SessionTranscript.Turn]) -> ResumedSession {
        let session = RecentAgentSession(harness: .claude, id: "s", cwd: "/tmp", title: "t", lastActivity: Date(),
                                         location: URL(fileURLWithPath: "/dev/null"))
        return ResumedSession(session: session, transcript: SessionTranscript(turns: turns), agentName: "Claude Code")
    }

    @Test func theLastRequestAndItsReplyOneBlockPerParagraph() {
        let blocks = resumed([
            .init(role: .user, text: "first question"),
            .init(role: .assistant, text: "first answer"),
            .init(role: .user, text: "why is text coming like this"),
            .init(role: .assistant, text: "Because of wrapping.\n\n- one\n- two"),
        ]).lastTurnBlocks
        #expect(blocks.map(\.markdown) == ["## You asked", "why is text coming like this",
                                           "## Claude Code replied", "Because of wrapping.", "- one\n- two"])
        #expect(blocks.map(\.kind) == [.heading, .paragraph, .heading, .paragraph, .list])
        #expect(blocks.allSatisfy { !$0.markdown.contains("\n\n") })
    }

    @Test func noTurnsNoDocument() {
        #expect(resumed([]).lastTurnBlocks.isEmpty)
    }
}
