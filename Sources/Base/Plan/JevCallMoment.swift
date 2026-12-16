import Foundation

/// The moments of a turn at which Jev is asked, each with its question set:
/// - early: once the partial has six content words, only `needs_board_memory`, to start the KB search.
/// - pause: first sentence-ending partial or silence; the final transcript waits up to 300 ms for it on the same words.
/// - final: only when `Decide.needsFinalCheck` says so.
/// - explain: on an answer turn, beside the voice, which never waits for it.
/// - post: after a respond turn's reply, whether to offer an agent.
public enum JevCallMoment: String, Sendable, CaseIterable {
    case early, pause, final, explain, post

    public static func traceLine(_ moment: JevCallMoment, latencyMilliseconds: Int, questions: Int,
                                 stateBytes: Int) -> String {
        "jev call moment=\(moment.rawValue) latency=\(latencyMilliseconds)ms questions=\(questions) "
            + "state_bytes=\(stateBytes)"
    }

    /// As sent.
    public static func stateBytes(_ state: [String: Any]) -> Int {
        (try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]))?.count ?? 0
    }
}
