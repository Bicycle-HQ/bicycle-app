import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Work
@testable import TestSupport

// VOI-232 fix round: rules that were still in AppModel and CanvasAssembly,
// now in Work, KnowledgeBase and Perceive. Each test pins what the app did.

@MainActor
private func manager(permissions: PermissionBroker? = nil) throws -> SessionManager {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("moved-rules-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return SessionManager(boardStore: BoardStore(directory: dir),
                          lookups: LookupCoordinator(runner: { _, _, _, _, _, _ in .failure(.cancelled) }),
                          permissions: permissions)
}

private func permissionRequest(id: String) -> PermissionRequest {
    let object: [String: Any] = [
        "type": "control_request",
        "request_id": id,
        "request": [
            "subtype": "can_use_tool", "tool_name": "Bash", "display_name": "Bash",
            "input": ["command": "rm -rf build"], "description": "", "permission_suggestions": [],
            "tool_use_id": "toolu_1",
        ] as [String: Any],
    ]
    let data = try! JSONSerialization.data(withJSONObject: object)
    guard case let .permissionRequest(parsed) = AgentProtocol.decode(line: String(decoding: data, as: UTF8.self))
    else { fatalError("fixture does not decode") }
    return parsed
}

@MainActor
private final class KeywordLog: RecognitionKeywordSource {
    var refreshed: [String] = []
    var generalKeywords: [String] { ["Canvas"] }
    func boardServerNames(harness: HarnessID, cwd: String) -> [String] { ["linear"] }
    func refreshBoard(harness: HarnessID, cwd: String) { refreshed.append("\(harness.rawValue) \(cwd)") }
}

@MainActor
@Suite("Rules moved out of the app layer (VOI-232)")
struct MovedAppRulesTests {

    @Test("a question's banner raises the session that asked; any other banner raises nothing")
    func bannerRaise() async throws {
        let broker = PermissionBroker(policy: .confirmEverything)
        let m = try manager(permissions: broker)
        let source = PermissionBroker.Source(boardName: "b", sessionID: "sess-1", cwd: "/repo",
                                             briefExcerpt: "clean up", token: "tok-1")
        let asking = Task { await broker.ask(permissionRequest(id: "req-1"), from: source) }
        #expect(await waitUntil(3) { @MainActor in broker.pending.count == 1 })
        let question = m.notifications.post(sessionLabel: "b", kind: .permission, permissionRequestID: "req-1")
        let closed = m.notifications.post(sessionLabel: "b", kind: .permission, permissionRequestID: "req-9")
        let plain = m.notifications.post(sessionLabel: "b", kind: .completion)

        #expect(m.sessionToRaise(forDismissedNotification: question.id) == "sess-1")
        #expect(m.sessionToRaise(forDismissedNotification: closed.id) == nil)
        #expect(m.sessionToRaise(forDismissedNotification: plain.id) == nil)

        broker.answer(requestID: "req-1", decision: .allow)
        _ = await asking.value
    }

    @Test("bring forward selects the session's board; an unknown session changes nothing")
    func bringForward() throws {
        let m = try manager()
        let board = m.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        m.selectedSessionID = nil
        m.bringForward(sessionID: "nobody")
        #expect(m.selectedSessionID == nil)
        m.bringForward(sessionID: "00000000-0000-4000-8000-00000000a001")
        #expect(m.selectedSessionID == board.id.uuidString)
    }

    @Test("a paste is talked about only while the live conversation is that board's")
    func isTalking() throws {
        let m = try manager()
        let board = m.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a001")!))
        #expect(m.isTalking(boardID: board.id, conversationIsLive: true, conversationSessionID: "00000000-0000-4000-8000-00000000a001"))
        #expect(!m.isTalking(boardID: board.id, conversationIsLive: false, conversationSessionID: "00000000-0000-4000-8000-00000000a001"))
        #expect(!m.isTalking(boardID: board.id, conversationIsLive: true, conversationSessionID: "other"))
        #expect(!m.isTalking(boardID: UUID(), conversationIsLive: true, conversationSessionID: "00000000-0000-4000-8000-00000000a001"))
    }

    @Test("the selected board is warmed with its harness; with none, only a selection change leaves")
    func warmSelectedBoard() throws {
        let m = try manager()
        let keywords = KeywordLog()
        m.selectedSessionID = nil
        m.warmSelectedBoard(retrieval: nil, leavesWhenNone: false) { keywords.refreshBoard(harness: $0, cwd: $1) }
        #expect(keywords.refreshed.isEmpty)

        let board = m.createBoard(name: "b", cwd: "/repo", target: .headless(agent: .codex, sessionID: UUID()))
        m.selectedSessionID = board.id.uuidString
        m.warmSelectedBoard(retrieval: nil, leavesWhenNone: true) { keywords.refreshBoard(harness: $0, cwd: $1) }
        #expect(keywords.refreshed == ["codex /repo"])
        #expect(m.keywordHarness(forSessionID: "unknown") == m.registry.defaultID)
        #expect(Board(name: "n", cwd: "", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!)).indexRepoPath == nil)
        #expect(board.indexRepoPath == "/repo")
    }

    @Test("Granite downloads at launch only with RAG on, an index, and no model on disk or a failed one")
    func embedderLaunchPolicy() {
        #expect(EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: true, hasRetrievalIndex: true, state: .notInstalled))
        #expect(EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: true, hasRetrievalIndex: true, state: .failed("x")))
        #expect(!EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: true, hasRetrievalIndex: true,
                                                       state: .installing(bytesOnDisk: 1)))
        #expect(!EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: true, hasRetrievalIndex: true,
                                                       state: .installed(bytesOnDisk: 1)))
        #expect(!EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: false, hasRetrievalIndex: true, state: .notInstalled))
        #expect(!EmbedderLaunchPolicy.installsAtLaunch(retrievalEnabled: true, hasRetrievalIndex: false, state: .notInstalled))
    }

    @Test("recognition keywords: the general ones with no board; with one, its keywords and a refresh of its apps")
    func recognitionKeywords() {
        let keywords = KeywordLog()
        #expect(RecognitionKeywords.resolve(board: nil, harness: .claude, source: keywords) == ["Canvas"])
        #expect(keywords.refreshed.isEmpty)
        let board = Board(name: "b", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID(uuidString: "00000000-0000-4000-8000-00000000a004")!))
        let found = RecognitionKeywords.resolve(board: board, harness: .claude, source: keywords)
        #expect(found == VoiceTranscriptionVocabulary.userKeywords(board: board, general: ["Canvas"],
                                                                   connectedServers: ["linear"]))
        #expect(keywords.refreshed == ["claude /repo"])
    }
}
