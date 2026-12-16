import Base
import Foundation

@MainActor
package protocol BrowserTabCanvases: AnyObject {
    /// `nil` when the board has no canvas open; else whether a tab opened.
    func openBrowserTab(at url: URL, onBoard boardID: UUID) -> Bool?
}

@MainActor
package final class BrowserTabOpener {
    package weak var host: (any AsideSpeaker)?
    private let manager: SessionManager
    private let canvases: any BrowserTabCanvases

    package init(manager: SessionManager, canvases: any BrowserTabCanvases) {
        self.manager = manager
        self.canvases = canvases
    }

    /// Opens the named site like an address bar entry, or Google's home page when none was named.
    package func openBrowserTab(site: String, in session: AgentSession) {
        let url = PreviewBrowserURLPolicy.destination(forInput: site)
        guard case let .board(boardID, _) = manager.conversationScope(for: session),
              let opened = canvases.openBrowserTab(at: url, onBoard: boardID) else {
            host?.speakAside(for: session, lane: nil, as: .aside, "I can't open a browser tab on that board right now.")
            return
        }
        if !opened {
            host?.speakAside(for: session, lane: nil, as: .aside, "I couldn't open a browser tab.")
        }
    }
}
