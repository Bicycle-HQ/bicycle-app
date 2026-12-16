import Foundation
import Synchronization

/// One trace line per turn timing every stage from the final words to the voice request. Trace only.
///     turn stages op=<id> asr_final→request=<ms> ... reply→sent=<ms> total=<ms>
/// Each value is the time since the previous stamp; an unmade stamp is `-` and the next covers its time.
/// Keyed by operation id; an untaken line is dropped when more than `kept` turns are open.
public enum TurnStages {
    public static let order = [
        "asr_final→request", "request→turn_start", "turn_start→decide", "paste_content", "context", "guess",
        "jev_pause_grace", "prefetch_take", "files_reload", "current_board", "code_look", "plan",
        "wait_final", "place_walk", "hold_check", "decide→reply", "reply_stage", "reply→sent",
    ]
    static let opening = "asr_final"
    static let kept = 16

    private struct Turn {
        var marks: [(String, ContinuousClock.Instant)] = []
    }

    private static let turns = Mutex<(open: [UUID: Turn], arrival: [UUID])>(([:], []))

    /// Any stamp on a turn not yet open opens it.
    public static func stamp(_ stage: String, _ operationID: UUID?) {
        guard let operationID else { return }
        let now = ContinuousClock.now
        turns.withLock { state in
            if state.open[operationID] == nil {
                state.open[operationID] = Turn()
                state.arrival.append(operationID)
                while state.arrival.count > kept {
                    state.open[state.arrival.removeFirst()] = nil
                }
            }
            state.open[operationID]?.marks.append((stage, now))
        }
    }

    /// `nil` when the turn has no stamps or its line was already taken.
    public static func take(_ operationID: UUID) -> String? {
        let turn: Turn? = turns.withLock { state in
            guard let turn = state.open.removeValue(forKey: operationID) else { return nil }
            state.arrival.removeAll { $0 == operationID }
            return turn
        }
        guard let turn, let first = turn.marks.first else { return nil }
        var spans: [String: Int] = [:]
        var previous = first.1
        for (stage, at) in turn.marks.dropFirst() where spans[stage] == nil {
            spans[stage] = milliseconds(previous.duration(to: at))
            previous = at
        }
        var fields = order.map { "\($0)=" + (spans[$0].map { "\($0)ms" } ?? "-") }
        if first.0 != opening { fields.insert("opened_at=\(first.0)", at: 0) }
        let total = milliseconds(first.1.duration(to: turn.marks.last?.1 ?? first.1))
        return "turn stages op=\(operationID) " + fields.joined(separator: " ") + " total=\(total)ms"
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1_000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }
}
