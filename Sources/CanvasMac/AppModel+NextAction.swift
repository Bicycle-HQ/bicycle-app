import Base
import JournalKit
import Work
import Foundation
import Observation

/// A new board's three starter pills, worked out once per board off the main thread.
@MainActor @Observable
final class StarterPillCache {
    static let shared = StarterPillCache()
    private var pills: [UUID: [StarterPill]] = [:]
    @ObservationIgnored private var reading: Set<UUID> = []

    /// `nil` until the board has been read; empty on a board that already has history.
    func pills(board: UUID, folder: String?, journal: Journal?) -> [StarterPill]? {
        if let found = pills[board] { return found }
        if reading.insert(board).inserted {
            Task.detached(priority: .utility) {
                let used = (try? journal?.hasEvents(boardID: board)) ?? false
                let found = used ? [] : await StarterPills.suggest(folder: folder)
                await MainActor.run { self.pills[board] = found }
            }
        }
        return nil
    }
}

extension AppModel {

    /// The same as the person saying the pill's words.
    func pressStarter(_ pill: StarterPill, board: Board) {
        Self.trace("starter pressed board=\(board.id.uuidString.prefix(8)) label=\(pill.label)")
        manager.sendTranscriptMessage(pill.words, to: manager.typedTurnSession(for: board))
    }

    /// The pill row's rule: the board's open ask, else starters on a board with no history, else nothing.
    func pillRow(board: Board) -> PillRow {
        if let ask = openAsks(board: board.id).last { return .ask(ask) }
        _ = voice.transcriptRevision
        guard board.resumedSession == nil, board.sessions == nil,
              TurnRecords.latest(boardID: board.id) == nil else { return .none }
        let folder = manager.hasNoProject(boardID: board.id) ? nil : board.cwd
        guard let pills = StarterPillCache.shared.pills(board: board.id, folder: folder, journal: journal),
              !pills.isEmpty else { return .none }
        return .starters(pills)
    }

    enum PillRow {
        case ask(OpenAsk)
        case starters([StarterPill])
        case none
    }
}
