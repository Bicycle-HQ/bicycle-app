import Foundation

/// Where turn records and their outcomes are saved and read back when a board opens.
public protocol TurnRecordLedger: Sendable {
    /// Saved without its outcomes; each outcome is its own row.
    func recordTurn(_ record: TurnRecord) throws
    func recordTurnOutcome(op: UUID, boardID: UUID, outcome: TurnRecord.Outcome) throws
    /// The board's last `count` turns, newest version of each, outcomes folded in, oldest first.
    func turnRecords(boardID: UUID, last count: Int) throws -> [TurnRecord]
}
