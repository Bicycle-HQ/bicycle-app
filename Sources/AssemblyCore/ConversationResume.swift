import Foundation
import Base
import Compose

// MARK: - Resume

/// Shared by the spoken and text-only pipelines, so each sees the other's turns.
public struct ConversationResume: Sendable {
    public let summary: String?
    public let turns: [ConversationMessage]

    public static let turnCount = 20

    public init(summary: String?, turns: [ConversationMessage]) {
        self.summary = summary
        self.turns = turns
    }

    public static func read(ledger: any ConversationLedger, scope: ConversationScope,
                            count: Int = turnCount) -> ConversationResume {
        ConversationResume(summary: (try? ledger.latestSummary(scope))?.text,
                           turns: (try? ledger.recentTurns(scope, count: count)) ?? [])
    }

    /// `afterRecord` runs after each ledger write with who spoke.
    public func history(ledger: any ConversationLedger, scope: ConversationScope,
                        afterRecord: @escaping @Sendable (JournalEvent.Speaker) -> Void = { _ in })
        -> ConversationHistoryStore {
        ConversationHistoryStore(
            ConversationHistory(messages: turns),
            sink: { role, text in
                let speaker: JournalEvent.Speaker = role == .user ? .user : .canvas
                if speaker == .canvas, Self.replayDropsReply(scope, text: text) {
                    afterRecord(speaker)
                    return
                }
                try ledger.recordTurn(scope, speaker: speaker, text: text)
                afterRecord(speaker)
            },
            agentSink: { text in
                try ledger.recordTurn(scope, speaker: .agent, text: text)
                afterRecord(.agent)
            },
            spokenUserSink: { id, text in
                try ledger.recordSpokenUserTurn(scope, id: id, text: text)
                Trace.line("chat heard turn written board="
                           + "\(scope.boardID.map { String($0.uuidString.prefix(8)) } ?? "-")"
                           + " id=\(id.uuidString.prefix(8)) chars=\(text.count)")
                afterRecord(.user)
            },
            replySink: { text, islandIDs in
                if Self.replayDropsReply(scope, text: text) {
                    afterRecord(.canvas)
                    return
                }
                try ledger.recordReply(scope, text: text, islandIDs: islandIDs)
                afterRecord(.canvas)
            })
    }

    /// On a board a chat is replayed onto, the voice model's replies are not written: they read as Bicycle asking the person.
    private static func replayDropsReply(_ scope: ConversationScope, text: String) -> Bool {
        guard ChatReplayBoards.shared.isReplaying(scope.boardID) else { return false }
        Trace.line("chat replay step voice reply not written to the chat board="
                   + "\(scope.boardID.map { String($0.uuidString.prefix(8)) } ?? "-") chars=\(text.count)")
        return true
    }
}
