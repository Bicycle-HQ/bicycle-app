import Foundation

/// A workflow: steps and edges (`.next`, fan-out, join, `.when` on a verdict, `.loop` at most `cap` rounds).
/// A loop without a cap fails `validate`. Flat JSON: `{"name", "steps": [{"id", "name", "instruction", "kind": "agent", "route": {"harness", "model",
/// "effort"}}, {..., "kind": "person", "question"}], "edges": [{"from", "to", "kind": "next" | "when" | "loop", "verdict", "cap"}]}`.
public struct WorkflowPlan: Codable, Sendable, Equatable {
    public var name: String
    public var steps: [WorkflowStep]
    public var edges: [WorkflowEdge]
    /// Set by `withInput`. Never saved or decoded.
    public var input: String?

    private enum CodingKeys: String, CodingKey { case name, steps, edges }

    public init(name: String, steps: [WorkflowStep], edges: [WorkflowEdge]) {
        self.name = name
        self.steps = steps
        self.edges = edges
    }

    public func step(_ id: String) -> WorkflowStep? { steps.first { $0.id == id } }

    /// Non-loop edges: the order steps run in.
    public var forwardEdges: [(index: Int, edge: WorkflowEdge)] {
        edges.enumerated().filter { !$0.element.isLoop }.map { ($0.offset, $0.element) }
    }

    /// With their index in `edges`.
    public var loopEdges: [(index: Int, edge: WorkflowEdge)] {
        edges.enumerated().filter { $0.element.isLoop }.map { ($0.offset, $0.element) }
    }

    /// Steps no forward edge leads into: they run first.
    public var entrySteps: [WorkflowStep] {
        let targets = Set(forwardEdges.map(\.edge.to))
        return steps.filter { !targets.contains($0.id) }
    }

    /// The step is told to end with a verdict line.
    public func needsVerdict(_ stepID: String) -> Bool {
        edges.contains { $0.from == stepID && $0.verdict != nil }
    }

    /// Via forward edges, `stepID` included.
    public func downstream(of stepID: String) -> Set<String> {
        var seen: Set<String> = [stepID]
        var queue = [stepID]
        while let next = queue.popLast() {
            for (_, edge) in forwardEdges where edge.from == next && seen.insert(edge.to).inserted {
                queue.append(edge.to)
            }
        }
        return seen
    }

    /// Adds `input` to each entry step's instruction; a person entry step shows it with its question.
    public func withInput(_ input: String?) -> WorkflowPlan {
        guard let input, !input.isEmpty else { return self }
        let entries = Set(entrySteps.map(\.id))
        var next = self
        next.input = input
        for index in next.steps.indices where entries.contains(next.steps[index].id) {
            let instruction = next.steps[index].instruction
            next.steps[index].instruction = instruction.isEmpty ? input : instruction + "\n\n" + input
        }
        return next
    }

    /// One readable sentence per problem; empty when it can run.
    public func validate() -> [String] {
        var problems: [String] = []
        let ids = steps.map(\.id)
        if steps.isEmpty { problems.append("The workflow has no steps.") }
        for id in Set(ids) where ids.filter({ $0 == id }).count > 1 {
            problems.append("Two steps have the id \(id).")
        }
        let known = Set(ids)
        for edge in edges {
            for end in [edge.from, edge.to] where !known.contains(end) {
                problems.append("An edge names step \(end), which is not in the workflow.")
            }
        }
        for (_, edge) in loopEdges where edge.cap.map({ $0 < 1 }) ?? true {
            problems.append("The loop from \(label(edge.from)) back to \(label(edge.to)) needs a cap.")
        }
        // A model or harness Canvas cannot run is named, never swapped for another.
        let harnesses: Set<HarnessID> = [.claude, .codex, .opencode, .pi]
        for step in steps {
            if let model = step.unknownModel {
                problems.append("\(step.name): \(model) is not a model Bicycle can run. Pick another model.")
            }
            if case let .agent(route) = step.kind, let harness = route.harness, !harnesses.contains(harness) {
                problems.append("\(step.name): \(harness.rawValue) is not an agent Bicycle can run. Pick another.")
            }
        }
        if !steps.isEmpty, entrySteps.isEmpty {
            problems.append("No step can start: every step waits for another.")
        }
        if hasForwardCycle() {
            problems.append("Some steps wait for each other in a circle. A step that repeats needs a loop with a cap.")
        }
        for (_, edge) in loopEdges where known.contains(edge.from) && known.contains(edge.to)
            && !downstream(of: edge.to).contains(edge.from) {
            problems.append("The loop from \(label(edge.from)) to \(label(edge.to)) does not go back to an earlier step.")
        }
        return problems
    }

    private func label(_ id: String) -> String { step(id)?.name ?? id }

    private func hasForwardCycle() -> Bool {
        let known = Set(steps.map(\.id))
        let forward = forwardEdges.map(\.edge).filter { known.contains($0.from) && known.contains($0.to) }
        var incoming = Dictionary(uniqueKeysWithValues: known.map { ($0, 0) })
        for edge in forward { incoming[edge.to, default: 0] += 1 }
        var ready = incoming.filter { $0.value == 0 }.map(\.key)
        var visited = 0
        while let next = ready.popLast() {
            visited += 1
            for edge in forward where edge.from == next {
                incoming[edge.to, default: 0] -= 1
                if incoming[edge.to] == 0 { ready.append(edge.to) }
            }
        }
        return visited < known.count
    }
}

public struct WorkflowStep: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// Nil route fields are filled by Jev.
        case agent(route: BackgroundRouteRequest)
        /// The answer is the step's output.
        case person(question: String)
    }

    public var id: String
    public var name: String
    public var instruction: String
    public var kind: Kind
    /// A model name the catalog does not know ("gemini"). `validate` then asks the person to pick, so it is never replaced silently.
    public var unknownModel: String?
    /// Read-only run whatever the defaults allow (e.g. one option's experiment). `read_only` in JSON.
    public var readOnly = false

    public init(id: String, name: String, instruction: String, kind: Kind, unknownModel: String? = nil,
                readOnly: Bool = false) {
        self.id = id
        self.name = name
        self.instruction = instruction
        self.kind = kind
        self.unknownModel = unknownModel
        self.readOnly = readOnly
    }

    /// Kept for names the catalog does not know.
    private struct RawRoute: Codable {
        var harness: String?
        var model: String?
        var effort: String?
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, instruction, kind, route, question
        case readOnly = "read_only"
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? id
        instruction = try container.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        switch try container.decodeIfPresent(String.self, forKey: .kind) ?? "agent" {
        case "person":
            kind = .person(question: try container.decodeIfPresent(String.self, forKey: .question) ?? instruction)
        case "agent":
            let route = try container.decodeIfPresent(BackgroundRouteRequest.self, forKey: .route) ?? .init()
            kind = .agent(route: route)
            let raw = try? container.decodeIfPresent(RawRoute.self, forKey: .route)
            if route.model == nil, let model = raw?.model?.trimmingCharacters(in: .whitespaces), !model.isEmpty {
                unknownModel = model
            }
        case let other:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container,
                                                   debugDescription: "step kind \(other) is neither agent nor person")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(instruction, forKey: .instruction)
        if readOnly { try container.encode(true, forKey: .readOnly) }
        switch kind {
        case let .agent(route):
            try container.encode("agent", forKey: .kind)
            if let unknownModel {
                try container.encode(RawRoute(harness: route.harness?.rawValue, model: unknownModel,
                                              effort: route.effort?.rawValue), forKey: .route)
            } else {
                try container.encode(route, forKey: .route)
            }
        case let .person(question):
            try container.encode("person", forKey: .kind)
            try container.encode(question, forKey: .question)
        }
    }
}

public enum WorkflowVerdict: String, Codable, Sendable, Equatable, CaseIterable {
    case approve
    case revise

    /// The structured field if returned, else the last `VERDICT:` line of `detail`. Nil when neither.
    public static func parse(structured: String?, detail: String) -> WorkflowVerdict? {
        if let structured, let verdict = word(structured) { return verdict }
        for line in detail.split(whereSeparator: \.isNewline).reversed() {
            let cleaned = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t*_`>#-"))
            guard cleaned.uppercased().hasPrefix("VERDICT:") else { continue }
            return word(String(cleaned.dropFirst("VERDICT:".count)))
        }
        return nil
    }

    /// Approve for a yes, revise otherwise.
    public static func fromPersonAnswer(_ answer: String) -> WorkflowVerdict {
        let words = answer.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        let yes = ["approve", "approved", "yes", "yep", "yeah", "ok", "okay", "lgtm", "looks good", "go ahead",
                   "ship it", "accept", "accepted", "good", "fine", "sure"]
        return yes.contains(where: { words == $0 || words.hasPrefix($0 + " ") || words.hasPrefix($0 + ",") })
            ? .approve : .revise
    }

    /// "no", "revise", "change the title" and a yes-with-"but" revise; otherwise as `fromPersonAnswer`.
    public static func fromSpokenAnswer(_ answer: String) -> WorkflowVerdict {
        let words = answer.lowercased().split { !$0.isLetter && $0 != "'" }.map(String.init)
        let revising: Set<String> = ["no", "nope", "not", "don't", "revise", "change", "fix", "redo", "again",
                                     "but", "instead", "rewrite", "rework"]
        if words.contains(where: revising.contains) { return .revise }
        return fromPersonAnswer(answer)
    }

    private static func word(_ text: String) -> WorkflowVerdict? {
        let first = text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: " \t*_`.\"'"))
            .split(whereSeparator: { !$0.isLetter }).first.map(String.init)
        switch first {
        case "approve", "approved": return .approve
        case "revise", "revision": return .revise
        default: return nil
        }
    }
}

public struct WorkflowEdge: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case next
        case when
        /// Back to an earlier step, on `verdict`, at most `cap` rounds.
        case loop
    }

    public var from: String
    public var to: String
    public var kind: Kind
    /// Nil for `.next`. Defaults: `.when` on `approve`, `.loop` on `revise`.
    public var verdict: WorkflowVerdict?
    /// `.loop` only. Required; nil fails `validate`.
    public var cap: Int?

    public init(from: String, to: String, kind: Kind = .next, verdict: WorkflowVerdict? = nil, cap: Int? = nil) {
        self.from = from
        self.to = to
        self.kind = kind
        switch kind {
        case .next: self.verdict = nil
        case .when: self.verdict = verdict ?? .approve
        case .loop: self.verdict = verdict ?? .revise
        }
        self.cap = cap
    }

    public static func next(_ from: String, _ to: String) -> WorkflowEdge { .init(from: from, to: to) }
    public static func when(_ verdict: WorkflowVerdict, _ from: String, _ to: String) -> WorkflowEdge {
        .init(from: from, to: to, kind: .when, verdict: verdict)
    }
    public static func loop(_ from: String, back to: String, cap: Int?, on verdict: WorkflowVerdict = .revise) -> WorkflowEdge {
        .init(from: from, to: to, kind: .loop, verdict: verdict, cap: cap)
    }

    public var isLoop: Bool { kind == .loop }

    /// `verdict` nil: the source gave none or was skipped.
    public func isTaken(by verdict: WorkflowVerdict?) -> Bool {
        guard let wanted = self.verdict else { return true }
        return verdict == wanted
    }

    private enum CodingKeys: String, CodingKey { case from, to, kind, verdict, cap }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decodeIfPresent(Kind.self, forKey: .kind) ?? .next
        self.init(from: try container.decode(String.self, forKey: .from),
                  to: try container.decode(String.self, forKey: .to),
                  kind: kind,
                  verdict: try container.decodeIfPresent(WorkflowVerdict.self, forKey: .verdict),
                  cap: try container.decodeIfPresent(Int.self, forKey: .cap))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(from, forKey: .from)
        try container.encode(to, forKey: .to)
        try container.encode(kind, forKey: .kind)
        try container.encodeIfPresent(verdict, forKey: .verdict)
        try container.encodeIfPresent(cap, forKey: .cap)
    }
}

/// `{"harness", "model", "effort"}`, each optional. `model` is a catalog id or tier word ("opus"); unknown decodes as nil for Jev to fill.
extension BackgroundRouteRequest: Codable {
    private enum CodingKeys: String, CodingKey { case harness, model, effort }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let harness = try container.decodeIfPresent(HarnessID.self, forKey: .harness)
        let modelName = try container.decodeIfPresent(String.self, forKey: .model)
        let model = modelName.flatMap { name in
            BackgroundModelCatalog.model(id: name)
                ?? BackgroundModelTier(rawValue: name.lowercased()).flatMap {
                    BackgroundModelCatalog.model(tier: $0, harness: harness)
                }
        }
        let effort = try container.decodeIfPresent(String.self, forKey: .effort).flatMap(ReasoningEffort.init(rawValue:))
        self.init(harness: harness, model: model, effort: effort)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(harness, forKey: .harness)
        try container.encodeIfPresent(model?.id, forKey: .model)
        try container.encodeIfPresent(effort?.rawValue, forKey: .effort)
    }
}
