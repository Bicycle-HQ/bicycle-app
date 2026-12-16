import Base
import Foundation

/// What the views read and press for a board's asks. `TurnRecords` owns the asks; this only reads and sends.
extension AppModel {

    /// Called once, from `init()`.
    func wireAsks() {
        TurnRecords.onAsksChanged { [weak self] boardID in
            Task { @MainActor in
                guard let self else { return }
                self.asksRevision += 1
                // A card's Send carries its ask's id, so the card is drawn again when an ask comes or goes.
                self.renderAgentRunIsland(boardID: boardID, journal: false)
                self.renderBrainstormIsland(boardID: boardID)
            }
        }
        systemNotifier.onAskAction = { [weak self] askID, actionID, _ in
            self?.accept(askID: askID, actionID: actionID)
        }
        islandActions.pressAsk = { [weak self] in self?.accept(askID: $0.askID, actionID: $0.actionID) }
    }

    /// The board's open asks, newest last.
    func openAsks(board: UUID) -> [OpenAsk] {
        _ = asksRevision
        return TurnRecords.openAsks(board: board)
    }

    /// The board's asks, open and answered, oldest first; an answered one shows its answer.
    func asks(board: UUID) -> [OpenAsk] {
        _ = asksRevision
        return TurnRecords.asks(board: board)
    }

    /// The one entry for a button press, from chat, pill row, island, card or notification: sent as a click turn
    /// on the ask's board with its label as the words. Decide answers it and marks the ask answered.
    func accept(askID: UUID, actionID: String) {
        guard let ask = TurnRecords.ask(id: askID)?.held.ask, ask.isOpen,
              let action = ask.actions.first(where: { $0.id == actionID }) else {
            Self.trace("ask press not sent ask=\(askID.uuidString.prefix(8)) action=\(actionID) reason=not open")
            return
        }
        guard let session = manager.boards.first(where: { $0.id == ask.boardID }).flatMap({ manager.session(for: $0) })
        else {
            Self.trace("ask press not sent ask=\(askID.uuidString.prefix(8)) reason=no session for its board")
            return
        }
        let press = AskPress(askID: askID, actionID: actionID)
        Self.trace("ask pressed ask=\(askID.uuidString.prefix(8)) action=\(actionID)")
        Task { [weak self] in
            guard let self else { return }
            if await self.voice.sendClick(action.label, originIslandID: nil, pressed: press,
                                          session: session) { return }
            Self.trace("ask press not put: no conversation or typed-turn lane ask=\(askID.uuidString.prefix(8))")
        }
    }
}
