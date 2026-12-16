import Base
import KnowledgeBase
import Foundation

@MainActor
package protocol GlobalKeyHost: AnyObject {
    associatedtype Session: Sendable & Equatable
    var selectedBoard: Board? { get }
    func session(for board: Board) -> Session?
    var conversationIsLive: Bool { get }
    var conversationIsTransitioning: Bool { get }
    func toggleConversation(session: Session, repoPath: String) async
    func stopConversation() async
    func contextState(for boardID: UUID) -> BoardContextState
    func showRefusal(_ reason: String)
    func hideHUD()
}
@MainActor
package final class GlobalKeyInput<Host: GlobalKeyHost> {
    package weak var host: Host?
    private var isToggling = false
    private var lastHotkeyRefusalAt = Date.distantPast
    package static var refusalQuietPeriod: TimeInterval { 5 }

    package init(host: Host? = nil) { self.host = host }

    package func activate() {
        guard let host, !isToggling, !host.conversationIsTransitioning else { return }
        // Stopping never depends on the selection: a live call must always be endable.
        if host.conversationIsLive {
            host.hideHUD()
            isToggling = true
            Task { [weak self, weak host] in
                defer { self?.isToggling = false }
                await host?.stopConversation()
            }
            return
        }

        let board = host.selectedBoard
        switch HotkeyTarget.resolve(selectedBoard: board,
                                    session: board.flatMap { host.session(for: $0) }) {
        case let .board(board, session):
            guard host.contextState(for: board.id).hotkeyMayToggle(conversationLive: false) else {
                host.showRefusal(BoardContextState.loadingTitle)
                return
            }
            host.hideHUD()
            isToggling = true
            Task { [weak self, weak host] in
                defer { self?.isToggling = false }
                await host?.toggleConversation(session: session, repoPath: board.cwd)
            }
        case let .none(reason):
            let now = Date()
            guard now.timeIntervalSince(lastHotkeyRefusalAt) > Self.refusalQuietPeriod else { return }
            lastHotkeyRefusalAt = now
            host.showRefusal(reason)
        }
    }
}
