import Foundation
import Synchronization
import Base

/// Rows are held per board; an `evict`ed board keeps its numbering and is read back from storage before reuse.
public final class MemoryConversationLedger: ConversationLedger, TurnIDReading, Sendable {
    public struct Row: Sendable, Equatable {
        public var scope: ConversationScope
        public var speaker: JournalEvent.Speaker
        public var text: String
        public var islandIDs: [String]
        /// Its revisions replace this row's text, as the Mac's journal fold does.
        public var spokenID: UUID?
        /// Stable per board (0 until numbered); saved as the journal row's `id`, which cloud sync tracks.
        public var seq: Int64
        /// A spoken revision keeps it.
        public var at: Date

        public init(scope: ConversationScope, speaker: JournalEvent.Speaker, text: String,
                    islandIDs: [String] = [], spokenID: UUID? = nil, seq: Int64 = 0, at: Date = Date()) {
            self.scope = scope
            self.speaker = speaker
            self.text = text
            self.islandIDs = islandIDs
            self.spokenID = spokenID
            self.seq = seq
            self.at = at
        }
    }

    private struct State {
        var boards: [UUID: [Row]] = [:]
        var sessions: [String: [Row]] = [:]
        /// Survives `evict`.
        var lastSeq: [UUID: Int64] = [:]
        var summaries: [ConversationScope: ConversationSummary] = [:]

        func rows(_ scope: ConversationScope) -> [Row] {
            switch scope {
            case let .board(id, _): boards[id, default: []].filter { $0.scope == scope }
            case let .session(id): sessions[id, default: []]
            }
        }
    }

    private let state = Mutex(State())
    private let onRecord: @Sendable (Row) -> Void
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() },
                onRecord: @escaping @Sendable (Row) -> Void = { _ in }) {
        self.now = now
        self.onRecord = onRecord
    }

    public var rows: [Row] {
        state.withLock { state in
            state.boards.keys.sorted { $0.uuidString < $1.uuidString }.flatMap { state.boards[$0] ?? [] }
                + state.sessions.keys.sorted().flatMap { state.sessions[$0] ?? [] }
        }
    }

    private func append(_ row: Row) {
        var row = row
        row.at = now()
        state.withLock { state in
            switch row.scope {
            case let .board(id, _):
                let seq = state.lastSeq[id, default: 0] + 1
                state.lastSeq[id] = seq
                row.seq = seq
                state.boards[id, default: []].append(row)
            case let .session(id):
                row.seq = Int64(state.sessions[id, default: []].count + 1)
                state.sessions[id, default: []].append(row)
            }
        }
        onRecord(row)
    }

    public func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {
        append(Row(scope: scope, speaker: speaker, text: text, islandIDs: []))
    }

    public func recordReply(_ scope: ConversationScope, text: String, islandIDs: [String]) throws {
        append(Row(scope: scope, speaker: .canvas, text: text, islandIDs: islandIDs))
    }

    /// The first revision is a new user row; later ones replace its text.
    public func recordSpokenUserTurn(_ scope: ConversationScope, id: UUID, text: String) throws {
        let revised: Row? = state.withLock { state in
            func revise(_ rows: inout [Row]) -> Row? {
                guard let index = rows.lastIndex(where: { $0.scope == scope && $0.spokenID == id }) else { return nil }
                rows[index].text = text
                return rows[index]
            }
            switch scope {
            case let .board(boardID, _): return revise(&state.boards[boardID, default: []])
            case let .session(sessionID): return revise(&state.sessions[sessionID, default: []])
            }
        }
        if let revised {
            onRecord(revised)
        } else {
            append(Row(scope: scope, speaker: .user, text: text, spokenID: id))
        }
    }

    public func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}

    // MARK: Boards

    public func rows(boardID: UUID) -> [Row] {
        state.withLock { $0.boards[boardID] ?? [] }
    }

    public func lastSeq(boardID: UUID) -> Int64 {
        state.withLock { $0.boards[boardID]?.last?.seq ?? 0 }
    }

    public func holds(boardID: UUID) -> Bool {
        state.withLock { !($0.boards[boardID] ?? []).isEmpty }
    }

    /// Does not tell `onRecord`. A row written before the restore that shares a number is renumbered after the stored ones.
    public func restore(_ restored: [Row], boardID: UUID) {
        guard !restored.isEmpty else { return }
        state.withLock { state in
            var restored = restored
            var last: Int64 = 0
            for index in restored.indices {
                if restored[index].seq <= last { restored[index].seq = last + 1 }
                last = restored[index].seq
            }
            var current = state.boards[boardID] ?? []
            for index in current.indices where current[index].seq <= last {
                last += 1
                current[index].seq = last
            }
            last = max(last, current.last?.seq ?? 0, state.lastSeq[boardID] ?? 0)
            state.lastSeq[boardID] = last
            state.boards[boardID] = restored + current
        }
    }

    /// Row numbering is kept, so a later row still follows the stored ones.
    public func evict(boardID: UUID) {
        state.withLock { state in
            state.boards[boardID] = nil
            state.summaries = state.summaries.filter { $0.key.boardID != boardID }
        }
    }

    public func remove(boardID: UUID) {
        state.withLock { state in
            state.boards[boardID] = nil
            state.lastSeq[boardID] = nil
            state.summaries = state.summaries.filter { $0.key.boardID != boardID }
        }
    }

    public func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        state.withLock { Self.messages($0.rows(scope).suffix(count)) }
    }

    public func turns(_ scope: ConversationScope, since: Date) throws -> [ConversationMessage] {
        state.withLock { Self.messages($0.rows(scope).filter { $0.at >= since }) }
    }

    private static func messages(_ rows: some Sequence<Row>) -> [ConversationMessage] {
        rows.compactMap { row in
            ConversationMessage.recorded(
                role: row.speaker == .user ? .user : row.speaker == .canvas ? .assistant : .context, text: row.text)
        }
    }

    public func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] {
        try recentTurns(scope, count: .max)
    }

    public func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? {
        state.withLock { $0.summaries[scope] }
    }

    public func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {
        state.withLock { $0.summaries[scope] = summary }
    }

    public func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }

    public func newestTurnID(_ scope: ConversationScope) throws -> Int64? {
        state.withLock { $0.rows(scope).last?.seq }
    }
}
