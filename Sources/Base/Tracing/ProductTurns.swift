import Foundation
import Synchronization

/// The per-turn accumulator behind the `voice_turn` product event: facts from several modules, keyed by operation id,
/// sent as one event at the next turn, after two minutes, or at quit. Words are compared locally for
/// `repeated_request` and never sent; only the last two normalised turns are held in memory.
public enum ProductTurns {
    public enum Input: String, Sendable {
        case voice, typed, click
    }

    private struct Pending {
        var input: Input
        var turnKind: String?
        var promptTokens: Int?
        var completionTokens: Int?
        var cachedTokens: Int?
        var interrupted = false
    }

    private struct State {
        var pending: [UUID: Pending] = [:]
        var current: UUID?
        var recent: [String] = []
    }

    private static let state = Mutex(State())

    static let sendAfter: TimeInterval = 120

    /// So "yes" said to two questions is not a repeat.
    static let repeatMinimumWords = 3

    public static func begin(_ operationID: UUID, input: Input, text: String, boardID: UUID? = nil) {
        let normalised = normalise(text)
        let (finished, repeated) = state.withLock { state -> ([(UUID, Pending)], Bool) in
            let finished = state.pending.filter { $0.key != operationID }.map { ($0.key, $0.value) }
            state.pending = state.pending.filter { $0.key == operationID }
            state.pending[operationID] = Pending(input: input)
            state.current = operationID
            guard input != .click, normalised.split(separator: " ").count >= repeatMinimumWords else {
                return (finished, false)
            }
            let repeated = state.recent.contains(normalised)
            state.recent = Array((state.recent + [normalised]).suffix(2))
            return (finished, repeated)
        }
        for (id, turn) in finished { send(id, turn) }
        TurnTracing.begin(operationID, input: input.rawValue, text: text)
        // Joins the web's trace: the turn started, and (a separate, flagged event) what was said.
        TraceEvents.decision("turn_started", ["input": .string(input == .voice ? "voice" : "typed"),
                                              "chars": .int(text.count),
                                              "trace_id": .string(TurnTracing.traceId(operationID))])
        TraceEvents.text(role: "user", text)
        TurnLedger.begin(operationID, boardID: boardID)
        if repeated {
            ProductEvents.capture("frustration_signal", ["reason": .string("repeated_request"),
                                                         "trace_id": .string(TurnTracing.traceId(operationID))])
        }
        afterDelay(sendAfter) { finish(operationID) }
    }

    public static func noteTurnKind(_ operationID: UUID, _ kind: String) {
        state.withLock { $0.pending[operationID]?.turnKind = kind }
    }

    public static func noteUsage(_ operationID: UUID, prompt: Int?, completion: Int?, cached: Int?) {
        state.withLock { state in
            guard state.pending[operationID] != nil else { return }
            state.pending[operationID]?.promptTokens = prompt
            state.pending[operationID]?.completionTokens = completion
            state.pending[operationID]?.cachedTokens = cached
        }
    }

    public static func noteInterrupted() {
        state.withLock { state in
            guard let current = state.current else { return }
            state.pending[current]?.interrupted = true
        }
    }

    /// At quit, before the analytics flush.
    public static func flushAll() {
        let all = state.withLock { state -> [(UUID, Pending)] in
            defer { state.pending = [:] }
            return state.pending.map { ($0.key, $0.value) }
        }
        for (id, turn) in all { send(id, turn) }
        TurnTracing.finishAll()
    }

    private static func finish(_ operationID: UUID) {
        guard let turn = state.withLock({ $0.pending.removeValue(forKey: operationID) }) else { return }
        send(operationID, turn)
    }

    private static func send(_ operationID: UUID, _ turn: Pending) {
        var properties: [String: ProductEventValue] = [
            "input": .string(turn.input.rawValue),
            "ended": .string(turn.interrupted ? "interrupted" : "completed"),
            "trace_id": .string(TurnTracing.traceId(operationID)),
        ]
        if let kind = turn.turnKind { properties["turn_kind"] = .string(kind) }
        if let value = turn.promptTokens { properties["prompt_tokens"] = .int(value) }
        if let value = turn.completionTokens { properties["completion_tokens"] = .int(value) }
        if let value = turn.cachedTokens { properties["cached_tokens"] = .int(value) }
        ProductEvents.capture("voice_turn", properties)
    }

    static func normalise(_ text: String) -> String {
        let kept = text.lowercased().unicodeScalars.map {
            CharacterSet.alphanumerics.contains($0) ? Character($0) : " "
        }
        return String(kept).split(separator: " ").joined(separator: " ")
    }
}
