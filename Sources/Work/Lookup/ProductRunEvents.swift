import Base
import Foundation
import Synchronization

/// Sends no brief, answer or path: only harness names, outcomes, counts and the run's random id.
public enum ProductRunEvents {
    public enum Outcome: String, Sendable {
        case answered, failed, timeout
        case cancelledByUser = "cancelled_by_user"
        case cancelledOther = "cancelled_other"
    }

    /// Seconds after a failed or cancelled run on the same board in which a new dispatch counts as a
    /// quick re-dispatch.
    static let redispatchWindow: TimeInterval = 120

    private static let lastBadEnd = Mutex<[UUID: Date]>([:])

    public static func started(_ run: WorkRun) {
        // A chat replay's runs start no agent and are not product use.
        guard !ChatReplayBoards.shared.isReplaying(run.scope.boardID) else { return }
        TurnTracing.bindRun(run.id)
        var properties: [String: ProductEventValue] = [
            "harness": .string(run.verb.rawValue),
            "task_id": .string(run.id.uuidString.lowercased()),
            "purpose": .string(run.purpose.rawValue),
        ]
        if let model = run.model { properties["model"] = .string(model) }
        if let effort = run.reasoningEffort.flagValue { properties["reasoning_effort"] = .string(effort) }
        if let turn = TurnTracing.turn(ofRun: run.id) { properties["trace_id"] = .string(TurnTracing.traceId(turn)) }
        ProductEvents.capture("agent_task_started", properties)
        guard run.purpose == .person, let boardID = run.scope.boardID else { return }
        let quick = lastBadEnd.withLock { ends -> Bool in
            guard let at = ends[boardID] else { return false }
            ends[boardID] = nil
            return run.startedAt.timeIntervalSince(at) <= redispatchWindow
        }
        if quick { frustration("agent_redispatched_quickly") }
    }

    public static func finished(_ run: WorkRun, outcome: Outcome, failure: LookupFailure? = nil,
                                answer: LookupAnswer? = nil) {
        guard !ChatReplayBoards.shared.isReplaying(run.scope.boardID) else { return }
        var properties: [String: ProductEventValue] = [
            "harness": .string(run.verb.rawValue),
            "task_id": .string(run.id.uuidString.lowercased()),
            "purpose": .string(run.purpose.rawValue),
            "outcome": .string(outcome.rawValue),
            "duration_s": .double(((run.finishedAt ?? Date()).timeIntervalSince(run.startedAt) * 10).rounded() / 10),
        ]
        if let failure { properties["failure_kind"] = .string(failureKind(failure)) }
        if let cost = answer?.costUSD { properties["cost_usd"] = .double(cost) }
        if let input = answer?.inputTokens { properties["input_tokens"] = .int(input) }
        if let output = answer?.outputTokens { properties["output_tokens"] = .int(output) }
        let turn = TurnTracing.turn(ofRun: run.id)
        if let turn { properties["trace_id"] = .string(TurnTracing.traceId(turn)) }
        let route = AgentRunDiagnosticsStore.route(run.id)
        let diagnostics = AgentRunDiagnosticsStore.take(run.id)
        if let model = diagnostics.map({ $0.model }) ?? run.model { properties["model"] = .string(model) }
        // When the model was dropped the effort went with it, so it reports "omitted".
        if let diagnostics {
            if let effort = diagnostics.effort {
                properties["reasoning_effort"] = .string(effort)
            } else if diagnostics.modelDecision == "not_listed" {
                properties["reasoning_effort"] = .string("omitted")
            }
        } else if let effort = run.reasoningEffort.flagValue {
            properties["reasoning_effort"] = .string(effort)
        }
        if let source = diagnostics?.routeSource ?? route?.source { properties["route_source"] = .string(source) }
        if let confidence = diagnostics?.routeConfidence ?? route?.confidence {
            properties["route_confidence"] = .double(confidence)
        }
        if let diagnostics {
            properties["model_sent"] = .string(diagnostics.model ?? "omitted")
            if let requested = diagnostics.modelRequested { properties["model_requested"] = .string(requested) }
            if let decision = diagnostics.modelDecision { properties["model_decision"] = .string(decision) }
            if let version = diagnostics.cliVersion { properties["cli_version"] = .string(version) }
            if let status = diagnostics.exitStatus { properties["exit_status"] = .int(Int(status)) }
            if outcome != .answered, let reason = diagnostics.failureReason {
                properties["failure_reason"] = .string(String(reason.prefix(2000)))
                if let source = diagnostics.failureSource { properties["failure_source"] = .string(source) }
            }
        }
        ProductEvents.capture("agent_task_finished", properties)
        if let diagnostics {
            ProductEvents.capture("agent_run_diagnostics",
                                  diagnosticsProperties(diagnostics, run: run, outcome: outcome, turn: turn))
        }
        traceTask(run, turn: turn, outcome: outcome, failure: failure, answer: answer, diagnostics: diagnostics)

        guard run.purpose == .person else { return }
        if outcome == .cancelledByUser { frustration("agent_cancelled_by_user") }
        if outcome != .answered, let boardID = run.scope.boardID {
            lastBadEnd.withLock { $0[boardID] = run.finishedAt ?? Date() }
        }
    }

    static func diagnosticsProperties(_ diagnostics: AgentRunDiagnostics, run: WorkRun, outcome: Outcome,
                                      turn: UUID?) -> [String: ProductEventValue] {
        var properties = diagnostics.eventProperties(sharesText: TurnTracing.sharesText)
        properties["task_id"] = .string(run.id.uuidString.lowercased())
        properties["purpose"] = .string(run.purpose.rawValue)
        properties["outcome"] = .string(outcome.rawValue)
        if let turn { properties["trace_id"] = .string(TurnTracing.traceId(turn)) }
        return properties
    }

    public static func rerouted(from: HarnessID, to: HarnessID) {
        ProductEvents.capture("agent_task_rerouted", [
            "harness_from": .string(from.rawValue),
            "harness_to": .string(to.rawValue),
        ])
        frustration("agent_rerouted")
    }

    public static func frustration(_ reason: String) {
        var properties: [String: ProductEventValue] = ["reason": .string(reason)]
        if let trace = TurnTracing.currentTraceId { properties["trace_id"] = .string(trace) }
        ProductEvents.capture("frustration_signal", properties)
    }

    /// A background agent's call never passes through Bicycle Cloud, so the Mac reports its
    /// `$ai_generation`.
    static func traceTask(_ run: WorkRun, turn: UUID?, outcome: Outcome, failure: LookupFailure?,
                          answer: LookupAnswer?, diagnostics: AgentRunDiagnostics? = nil) {
        guard TurnTracing.analyticsOn else { return }
        let ended = run.finishedAt ?? Date()
        let failed = outcome == .failed || outcome == .timeout
        var attributes: [String: ProductEventValue] = [
            "canvas.agent.harness": .string(run.verb.rawValue),
            "canvas.agent.outcome": .string(outcome.rawValue),
            "canvas.agent.purpose": .string(run.purpose.rawValue),
            "canvas.task_id": .string(run.id.uuidString.lowercased()),
            "canvas.agent.duration_s": .double(ended.timeIntervalSince(run.startedAt)),
        ]
        if let cost = answer?.costUSD { attributes["canvas.agent.cost_usd"] = .double(cost) }
        if let failure { attributes["canvas.agent.failure_kind"] = .string(failureKind(failure)) }
        if let diagnostics {
            if let model = diagnostics.model { attributes["canvas.agent.model"] = .string(model) }
            if let effort = diagnostics.effort { attributes["canvas.agent.reasoning_effort"] = .string(effort) }
            if let version = diagnostics.cliVersion { attributes["canvas.agent.cli_version"] = .string(version) }
            if let status = diagnostics.exitStatus { attributes["canvas.agent.exit_status"] = .int(Int(status)) }
            if let first = diagnostics.firstStdoutS { attributes["canvas.agent.first_stdout_s"] = .double(first) }
            if failed, let reason = diagnostics.failureReason {
                attributes["canvas.agent.failure_reason"] = .string(String(reason.prefix(1000)))
            }
        }
        let key = "turn.agent_task.\(run.id)"
        let spanID = TurnTracing.record(turn, "turn.agent_task", key: key, start: run.startedAt, end: ended,
                                        attributes: attributes,
                                        error: failed ? (failure.map(failureKind) ?? outcome.rawValue) : nil)

        let traceID = turn.map(TurnTracing.traceId) ?? TurnTracingRandom.hex(16)
        var generation: [String: ProductEventValue] = [
            "$ai_trace_id": .string(traceID),
            "$ai_span_id": .string(TurnTracingRandom.hex(8)),
            "$ai_span_name": .string("agent_task"),
            "$ai_model": .string(run.verb.rawValue),
            "$ai_provider": .string(run.verb.rawValue),
            "$ai_latency": .double(ended.timeIntervalSince(run.startedAt)),
            "$ai_is_error": .bool(failed),
        ]
        if let spanID { generation["$ai_parent_id"] = .string(spanID) }
        if let value = answer?.inputTokens { generation["$ai_input_tokens"] = .int(value) }
        if let value = answer?.outputTokens { generation["$ai_output_tokens"] = .int(value) }
        if let cost = answer?.costUSD { generation["$ai_total_cost_usd"] = .double(cost) }
        if failed {
            generation["$ai_error"] = .string(diagnostics?.failureReason.map { String($0.prefix(1000)) }
                                              ?? failure.map(failureKind) ?? outcome.rawValue)
        }
        if TurnTracing.sharesText {
            let brief = run.requestBrief
            if let input = try? JSONSerialization.data(withJSONObject: [["role": "user", "content": brief]]) {
                generation["$ai_input"] = .json(String(decoding: input, as: UTF8.self))
            }
            let reply = answer?.detail ?? (failure.map { String(describing: $0) } ?? "")
            if let output = try? JSONSerialization.data(withJSONObject: [["role": "assistant", "content": reply]]) {
                generation["$ai_output_choices"] = .json(String(decoding: output, as: UTF8.self))
            }
        }
        ProductEvents.capture("$ai_generation", generation)
    }

    /// Case name only; the payload can carry stderr or the agent's words.
    static func failureKind(_ failure: LookupFailure) -> String {
        let described = String(describing: failure)
        return String(described.prefix { $0 != "(" })
    }
}
