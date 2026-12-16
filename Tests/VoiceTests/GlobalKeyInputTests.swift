import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Perceive

@MainActor
private final class FakeKeyHost: GlobalKeyHost {
    typealias Session = String
    var selectedBoard: Board?
    var sessions: [UUID: String] = [:]
    var conversationIsLive = false
    var conversationIsTransitioning = false
    var context: BoardContextState = .ready
    var refusals: [String] = []
    var toggled: [(session: String, repoPath: String)] = []
    var stops = 0
    var hidden = 0
    var toggleContinuation: CheckedContinuation<Void, Never>?
    var suspendToggle = false

    func session(for board: Board) -> String? { sessions[board.id] }
    func toggleConversation(session: String, repoPath: String) async {
        toggled.append((session, repoPath))
        if suspendToggle { await withCheckedContinuation { toggleContinuation = $0 } }
    }
    func stopConversation() async { stops += 1; conversationIsLive = false }
    func contextState(for boardID: UUID) -> BoardContextState { context }
    func showRefusal(_ reason: String) { refusals.append(reason) }
    func hideHUD() { hidden += 1 }
}

@MainActor
private func poll(_ condition: () -> Bool) async -> Bool {
    for _ in 0..<150 {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return condition()
}

@MainActor
@Suite("GlobalKeyInput")
struct GlobalKeyInputTests {
    private func host(withBoard: Bool = true) -> (FakeKeyHost, Board) {
        let host = FakeKeyHost()
        let board = Board(name: "canvas", cwd: "/repo", target: .headless(agent: .claude, sessionID: UUID()))
        if withBoard {
            host.selectedBoard = board
            host.sessions[board.id] = "selected-session"
        }
        return (host, board)
    }

    @Test("no selected board refuses once, without opening a microphone")
    func refusedOnceThenQuiet() {
        let (host, _) = host(withBoard: false)
        let key = GlobalKeyInput(host: host)
        key.activate()
        key.activate()
        #expect(host.refusals == ["Select a board first — the key acts on the board you have selected."])
        #expect(host.toggled.isEmpty && host.stops == 0)
    }

    @Test("activation starts Talk on the selected board's session")
    func startsSelectedBoard() async {
        let (host, board) = host()
        let key = GlobalKeyInput(host: host)
        key.activate()
        #expect(await poll { host.toggled.count == 1 })
        #expect(host.toggled.first?.session == "selected-session")
        #expect(host.toggled.first?.repoPath == board.cwd)
        #expect(host.hidden == 1)
    }

    @Test("starting waits for board context")
    func refusedWhileLoading() {
        let (host, _) = host()
        host.context = .loading
        let key = GlobalKeyInput(host: host)
        key.activate()
        #expect(host.refusals == [BoardContextState.loadingTitle])
        #expect(host.toggled.isEmpty)
    }

    @Test("a board without a session cannot start a call")
    func missingSession() {
        let (host, board) = host()
        host.sessions = [:]
        let key = GlobalKeyInput(host: host)
        key.activate()
        #expect(host.refusals == ["\(board.name) has no running session — reattach it in Bicycle."])
        #expect(host.toggled.isEmpty)
    }

    @Test("an active call stops even without a board, session, or loaded context")
    func stopsRegardlessOfTarget() async {
        let (host, _) = host(withBoard: false)
        host.conversationIsLive = true
        host.context = .loading
        let key = GlobalKeyInput(host: host)
        key.activate()
        #expect(await poll { host.stops == 1 })
        #expect(host.toggled.isEmpty && host.refusals.isEmpty)
    }

    @Test("startup and shutdown transitions ignore extra presses")
    func ignoresTransitions() async {
        let (host, _) = host()
        host.conversationIsTransitioning = true
        let key = GlobalKeyInput(host: host)
        key.activate()
        await Task.yield()
        #expect(host.toggled.isEmpty && host.stops == 0)
    }

    @Test("rapid presses cannot overlap async toggles; later presses still work")
    func serializesToggles() async {
        let (host, _) = host()
        host.suspendToggle = true
        let key = GlobalKeyInput(host: host)
        key.activate()
        key.activate()
        #expect(await poll { host.toggleContinuation != nil })
        key.activate()
        #expect(host.toggled.count == 1)
        host.toggleContinuation?.resume()
        host.toggleContinuation = nil
        host.suspendToggle = false
        for _ in 0..<10 { await Task.yield() }
        key.activate()
        #expect(await poll { host.toggled.count == 2 })
    }
}
