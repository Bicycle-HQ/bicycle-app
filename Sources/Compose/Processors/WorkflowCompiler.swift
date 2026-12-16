import Base
import Foundation

// Nothing runs until the person confirms the plan on the plan sheet.

/// Writes a `WorkflowPlan` from the person's words, or from a drawing and
/// the person's words, with one model call and no tools.
public struct WorkflowCompiler: WorkflowCompiling {

    public typealias ModelCall = @Sendable (_ instructions: String, _ message: String) async throws -> String

    public static let defaultTimeout: TimeInterval = 30
    public static let maxOutputTokens = 1_500

    private let call: ModelCall
    private let timeout: TimeInterval
    private let trace: @Sendable (String) -> Void

    public init(timeout: TimeInterval = WorkflowCompiler.defaultTimeout,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
                call: @escaping ModelCall) {
        self.call = call
        self.timeout = timeout
        self.trace = trace
    }

    // MARK: - The call

    public func compile(words: String, drawing: String?) async -> WorkflowDraft {
        let message = Self.message(words: words, drawing: drawing)
        let call = self.call
        let timeout = self.timeout
        // The timeout always wins: a task group would wait for a call that ignores cancellation.
        let gate = ResumeOnce()
        let reply: Result<String, CompileFailure> = await withCheckedContinuation { continuation in
            let work = Task {
                let result: Result<String, CompileFailure>
                do { result = .success(try await call(Self.systemPrompt, message)) } catch {
                    result = .failure(.failed(error.localizedDescription))
                }
                if gate.claim() { continuation.resume(returning: result) }
            }
            Task {
                try? await sleepWithoutStalling(seconds: timeout)
                if gate.claim() {
                    work.cancel()
                    continuation.resume(returning: .failure(.timedOut))
                }
            }
        }
        switch reply {
        case let .failure(failure):
            trace("workflow compile failed: \(failure)")
            return WorkflowDraft(words: words, drawing: drawing, plan: nil,
                                 problems: ["Bicycle could not write the plan. Try describing the steps again."])
        case let .success(text):
            guard let plan = Self.decode(text) else {
                trace("workflow compile failed: the reply was not a plan (\(text.count) chars)")
                return WorkflowDraft(words: words, drawing: drawing, plan: nil,
                                     problems: ["Bicycle could not read a plan from that. Try describing the steps again."])
            }
            let problems = plan.validate()
            trace("workflow compiled name=\(plan.name) steps=\(plan.steps.count) edges=\(plan.edges.count)"
                  + " problems=\(problems.count)")
            return WorkflowDraft(words: words, drawing: drawing, plan: plan, problems: problems)
        }
    }

    private final class ResumeOnce: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }

    private enum CompileFailure: Error, CustomStringConvertible {
        case failed(String)
        case timedOut

        var description: String {
            switch self {
            case let .failed(reason): "error — \(reason)"
            case .timedOut: "timed out"
            }
        }
    }

    // MARK: - Message and reply

    public static func message(words: String, drawing: String?) -> String {
        var parts: [String] = []
        if let drawing, !drawing.isEmpty {
            parts.append("The drawing (the selected part of the whiteboard):\n" + drawing)
        }
        parts.append("The person's words: \"\(words.trimmingCharacters(in: .whitespacesAndNewlines))\"")
        return parts.joined(separator: "\n\n")
    }

    /// The outermost JSON object, fenced or not. Nil when none decodes.
    public static func decode(_ reply: String) -> WorkflowPlan? {
        guard let start = reply.firstIndex(of: "{"), let end = reply.lastIndex(of: "}"), start < end,
              let data = String(reply[start...end]).data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WorkflowPlan.self, from: data)
    }

    // MARK: - The prompt

    /// The model names a person may say, and the route each one means: every
    /// tier in the catalog with its harness, then the harness names alone.
    static var modelTable: String {
        var rows: [String] = []
        var seen = Set<BackgroundModelTier>()
        for model in BackgroundModelCatalog.models where seen.insert(model.tier).inserted {
            rows.append("- \(model.tier.displayName): {\"harness\": \"\(model.harness.rawValue)\","
                        + " \"model\": \"\(model.tier.rawValue)\"}")
        }
        rows.append("- Claude, with no model named: {\"harness\": \"claude\"}")
        rows.append("- Codex, GPT or GPT-x, with no model named: {\"harness\": \"codex\"}")
        return rows.joined(separator: "\n")
    }

    public static var systemPrompt: String {
        """
        You turn a person's description of a workflow of agent steps into JSON. The source is their words, \
        or a drawing of boxes and arrows plus their words. Reply with one JSON object and nothing else.

        The shape:
        {"name": "Review loop",
         "steps": [
          {"id": "s1", "name": "Draft", "kind": "agent", "instruction": "Write the launch post.", \
        "route": {"harness": "claude", "model": "opus"}},
          {"id": "s2", "name": "Review", "kind": "agent", "instruction": "Review the draft for accuracy.", \
        "route": {"harness": "codex", "model": "sol"}},
          {"id": "s3", "name": "Sign-off", "kind": "person", "instruction": "Approve the final post.", \
        "question": "Is the post ready to publish?"}],
         "edges": [
          {"from": "s1", "to": "s2", "kind": "next"},
          {"from": "s2", "to": "s1", "kind": "loop", "verdict": "revise", "cap": 5},
          {"from": "s2", "to": "s3", "kind": "next"}]}

        Steps:
        - One step for each piece of work the source names, in order. Ids are s1, s2, s3 and so on.
        - "name" is short: one to three words.
        - "instruction" tells that step what to do, written from the source. Keep the person's subject \
        and constraints. Do not add work the source does not ask for.
        - "Ask me", "check with me" or "wait for my OK" is a step with "kind": "person" and a "question" \
        to ask the person. It has no route.

        Routes:
        - A model or agent the source names for a step maps to the route fields:
        \(modelTable)
        - A reasoning level the source names goes in "effort": low, medium, high, xhigh or max.
        - A model that is not in the list (Gemini, for example) goes in "model" as the source says it.
        - A step whose model the source does not name gets "route": {}. Never choose a model yourself.

        Edges:
        - "next": the target runs after the source step. Several edges out of one step run their \
        targets at the same time; a step with several edges into it waits for all of them.
        - "when" with "verdict" "approve" or "revise": taken only when the source step ends with that \
        verdict ("if the reviewer approves, publish").
        - "loop": back to an earlier step, or to the same step, while the source step says "revise" \
        ("loop until Sol approves"). It goes from the step that decides back to the step that redoes the \
        work. The loop's source step may also have "next" edges; they run once it approves.
        - Every loop has "cap": the most rounds the source states ("max 5", "at most three times", \
        "up to 4 rounds"). When the source states no number, leave "cap" out. Never invent a cap.

        A drawing:
        - Boxes are steps and arrows are edges, with the box keys (n1, n2) as the drawing's names for \
        them. A step drawn as a box takes that box's key as its id ("n1", "n2"), so Bicycle can light the \
        box while the step runs. A step with no box of its own gets s1, s2.
        - An arrow's label or the notes on it are its condition ("if approved", "until approved") or its \
        cap ("max 3"). A diamond is a decision: the step before it decides, and the diamond's labelled \
        arrows become "when" or "loop" edges from that step. Do not make a diamond a step.
        - Notes may name a step's model or add to its instruction.
        - The person's words add to the drawing, and win where the two disagree.

        "name" for the workflow is two to four words.
        """
    }
}
