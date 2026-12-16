import Foundation

/// The one owner of "do new words continue the pending turn?". It reads only what the
/// turn's record says became of its words (part `words`), never a flag kept beside it.
public enum TurnWords {
    public enum Outcome: String, Sendable {
        /// A reply to the turn began.
        case answered
        /// The reply was cut before the person heard it: they were still finishing their sentence.
        case unheard
        /// The turn changed something: a tool call or a staged board change.
        case acted
        /// The turn was abandoned.
        case cancelled
        /// An earlier conversation heard these words and never answered them; this turn asks them again.
        case carried
    }

    static let part = "words"

    /// The same outcome twice in a row is noted once.
    public static func note(_ outcome: Outcome, op: UUID, words: String? = nil) {
        guard outcomes(op).last != outcome else { return }
        Trace.line("turn words op=\(TurnLedger.short(op)) outcome=\(outcome.rawValue)")
        TurnRecords.append(op: op, TurnRecord.Outcome(part: part, state: outcome.rawValue, reason: words))
    }

    /// Never after the turn acted or was cancelled. Spoken words join until a reply was heard; typed words are
    /// whole when sent, so they join only a turn whose latest reply was cut unheard.
    public static func continues(_ op: UUID, spoken: Bool) -> Bool {
        let notes = outcomes(op)
        if isSpent(notes) { return false }
        if spoken { return !notes.contains(.answered) || notes.contains(.unheard) }
        return notes.last { $0 == .answered || $0 == .unheard } == .unheard
    }

    public static func isSpent(_ op: UUID) -> Bool { isSpent(outcomes(op)) }

    /// The words an earlier conversation left unanswered, when this turn asks them again.
    public static func carriedFrom(_ op: UUID) -> String? {
        TurnRecords.outcomes(for: op).last { $0.part == part && $0.state == Outcome.carried.rawValue }?.reason
    }

    private static func isSpent(_ notes: [Outcome]) -> Bool {
        notes.contains(.acted) || notes.contains(.cancelled)
    }

    private static func outcomes(_ op: UUID) -> [Outcome] {
        TurnRecords.outcomes(for: op).compactMap { $0.part == part ? Outcome(rawValue: $0.state) : nil }
    }
}
