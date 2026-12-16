import Base
import BrowserKit
import Foundation
import Stage
import Work

/// The views in play on a board, for `TaskBrief`: its browser tabs and previews, and the notepad when asked for.
@MainActor
enum TaskBriefViews {
    static func lines(boardID: UUID?, registry: CanvasCoordinatorRegistry?, notepad: Bool = false) -> [String] {
        guard let boardID, let coordinator = registry?.coordinator(for: boardID) else { return [] }
        var lines = coordinator.canvas.islands.compactMap { island -> String? in
            guard let preview = island.island?.preview else { return nil }
            let driver = BrowserTabRegistry.shared.driver(id: island.id)
            let url = driver?.url?.absoluteString ?? preview.url.absoluteString
            let title = driver?.title ?? preview.title
            let kind = preview.trust == .browser ? "Browser tab" : "Preview"
            return "\(kind) \(island.id): " + (title.isEmpty ? url : "\u{201C}\(title)\u{201D} at \(url)")
        }
        if notepad, let id = coordinator.notepadID, let text = coordinator.editableMarkdown(id),
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("Notepad on the board:\n" + text)
        }
        return lines
    }

    static func island(_ id: String?, boardID: UUID?, registry: CanvasCoordinatorRegistry?) -> TaskBrief.Island? {
        guard let id, let boardID else { return nil }
        return TaskBrief.Island(registry?.surface(for: boardID)?.document[id])
    }
}

extension AppModel {
    func installBriefReaders() {
        manager.boardViews = { [weak self] boardID, notepad in
            TaskBriefViews.lines(boardID: boardID, registry: self?.canvasRegistry, notepad: notepad)
        }
        manager.boardIsland = { [weak self] boardID, islandID in
            TaskBriefViews.island(islandID, boardID: boardID, registry: self?.canvasRegistry)
        }
        voice.agentBriefBoard = { [weak self] boardID, islandID, notepad in
            self?.briefBoard(boardID: boardID, islandID: islandID, notepad: notepad) ?? TaskBrief.Board()
        }
    }

    /// Work about the agent-run card, or with no island while its send is unbound, takes the card's board half.
    func briefBoard(boardID: UUID?, islandID: String?, notepad: Bool) -> TaskBrief.Board {
        guard let boardID, let run = AgentRunStore.shared.session(board: boardID), let card = run.islandID,
              islandID.map({ $0 == card || $0 == run.docID }) ?? (run.workRunID == nil)
        else { return manager.agentBriefBoard(boardID: boardID, islandID: islandID, notepad: notepad) }
        return cardBoard(run, boardID: boardID, islandID: islandID, notepad: notepad)
    }

    /// The board half of a brief about the agent-run card: the talk since it opened, without the words its form took.
    func cardBoard(_ run: AgentRunSession, boardID: UUID, islandID: String? = nil, notepad: Bool = false,
                   views: [String] = []) -> TaskBrief.Board {
        var board = manager.agentBriefBoard(boardID: boardID, islandID: islandID, notepad: notepad, views: views,
                                            since: run.openedAt)
        board.leaveOutFormInput(run)
        return board
    }
}
