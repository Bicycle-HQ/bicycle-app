import Foundation

// The agent run's pictures, built by code from the plan and git with no model call. Only `shape.links` comes from the model.

public enum AgentRunFigure {

    /// Also the most files outside the plan.
    static let partCap = 8
    static let extraCap = 4

    /// Its file name.
    static func label(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.count > 28 ? String(name.prefix(27)) + "…" : name
    }

    static func cut(_ text: String, _ cap: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > cap ? String(line.prefix(cap - 1)) + "…" : line
    }

    /// Each path once, at most `partCap`.
    static func drawnParts(_ run: AgentRunSession) -> [AgentRunSession.Part] {
        var seen = Set<String>()
        return Array(run.shownParts.filter { seen.insert($0.path).inserted }.prefix(partCap))
    }

    /// By path.
    static func nodeIDs(_ parts: [AgentRunSession.Part]) -> [String: String] {
        Dictionary(parts.enumerated().map { ($0.element.path, "p\($0.offset + 1)") }, uniquingKeysWith: { first, _ in first })
    }

    /// Links whose two ends are parts the card shows.
    public static func shownLinks(_ run: AgentRunSession) -> [AgentRunSession.Link] {
        let paths = Set(drawnParts(run).map(\.path))
        return run.links.filter { paths.contains($0.from) && paths.contains($0.to) }
    }

    /// Slice 0, the tracer, is marked. `nil` with fewer than two slices.
    public static func slices(_ run: AgentRunSession) -> LoopFigure? {
        guard run.sliced, run.steps.count >= 2 else { return nil }
        let nodes = run.steps.enumerated().map { index, step in
            LoopFigure.Node(id: "s\(index)", label: index == 0 ? "Slice 0 · tracer" : "Slice \(index)",
                            detail: cut(step.action, 60), tone: index == 0 ? "accent" : "")
        }
        let edges = (1..<run.steps.count).map { index in
            LoopFigure.Edge(from: "s\(index - 1)", to: "s\(index)", carries: "then")
        }
        return LoopFigure(nodes: nodes, edges: edges, kind: "user_flow", title: "The slices, in order")
    }

    /// `nil` when no link names two shown parts.
    public static func parts(_ run: AgentRunSession) -> LoopFigure? {
        let links = shownLinks(run)
        guard !links.isEmpty else { return nil }
        let linked = Set(links.flatMap { [$0.from, $0.to] })
        let shown = drawnParts(run).filter { linked.contains($0.path) }
        let ids = nodeIDs(shown)
        let nodes = shown.map { part in
            LoopFigure.Node(id: ids[part.path] ?? part.path, label: label(part.path),
                            detail: cut(part.symbol.isEmpty ? part.why : part.symbol, 40), tone: "")
        }
        let edges = links.compactMap { link -> LoopFigure.Edge? in
            guard let from = ids[link.from], let to = ids[link.to] else { return nil }
            return LoopFigure.Edge(from: from, to: to, carries: cut(link.carries, 40))
        }
        return LoopFigure(nodes: nodes, edges: edges, kind: "data_flow", title: "What moves between the parts")
    }

    /// The plan's parts beside git's view after the run, each marked changed or not, plus unplanned
    /// files (marked added). `nil` when the plan named no part and git shows no change.
    public static func saidVersusBuilt(_ run: AgentRunSession, back: AgentRunBack)
        -> (plan: LoopFigure, built: LoopFigure)? {
        saidVersusBuilt(run, changed: back.facts.changedFiles)
    }

    /// `changed`: the files git shows the run changed.
    public static func saidVersusBuilt(_ run: AgentRunSession, changed: [String])
        -> (plan: LoopFigure, built: LoopFigure)? {
        let planned = drawnParts(run)
        guard !planned.isEmpty || !changed.isEmpty else { return nil }
        func exact(_ file: String, _ path: String) -> Bool {
            let trimmed = path.hasPrefix("./") ? String(path.dropFirst(2)) : path
            return file == trimmed || file.hasSuffix("/" + trimmed) || trimmed.hasSuffix("/" + file)
        }
        let ids = nodeIDs(planned)
        let links = shownLinks(run)
        var planNodes: [LoopFigure.Node] = []
        var builtNodes: [LoopFigure.Node] = []
        for part in planned {
            let id = ids[part.path] ?? part.path
            planNodes.append(LoopFigure.Node(id: id, label: label(part.path), detail: cut(part.why, 40), tone: ""))
            let hit = changed.contains { AgentRunBack.sameFile($0, part.path) }
            builtNodes.append(LoopFigure.Node(id: id, label: label(part.path), detail: hit ? "changed" : "not changed",
                                              tone: hit ? "good" : "warning", change: hit ? "changed" : "same"))
        }
        let extras = changed.filter { file in !planned.contains { exact(file, $0.path) } }
        for (index, file) in extras.prefix(extraCap).enumerated() {
            let near = AgentRunHelpers.inPlanFolder(file, planned.map(\.path))
            builtNodes.append(LoopFigure.Node(id: "x\(index + 1)", label: label(file),
                                              detail: near ? "not planned, near a planned part" : "not in the plan",
                                              tone: "warning", change: "added"))
        }
        if extras.count > extraCap {
            builtNodes.append(LoopFigure.Node(id: "x_more", label: "\(extras.count - extraCap) more files",
                                              detail: "not in the plan", tone: "warning", change: "added"))
        }
        // Arrows show what the plan meant to move, not what git proves.
        let planEdges = links.compactMap { link -> LoopFigure.Edge? in
            guard let from = ids[link.from], let to = ids[link.to] else { return nil }
            return LoopFigure.Edge(from: from, to: to, carries: cut(link.carries, 40))
        }
        let builtEdges = planEdges.map { edge -> LoopFigure.Edge in
            var edge = edge
            edge.change = "same"
            return edge
        }
        guard !builtNodes.isEmpty else { return nil }
        let plan = LoopFigure(nodes: planNodes.isEmpty ? [LoopFigure.Node(id: "none", label: "No part named",
                                                                          detail: "the plan named no file", tone: "")]
                                                       : planNodes,
                              edges: planEdges, kind: "data_flow", title: "Plan")
        let built = LoopFigure(nodes: builtNodes, edges: builtEdges, kind: "data_flow", title: "Built")
        return (plan, built)
    }

    /// Prefixed to the diff handed to the code-change pack: the brief and said-versus-built, by part.
    public static func reviewPreface(_ run: AgentRunSession, changed: [String]) -> String {
        var lines = ["This change is an agent's work against a brief that the person sent.",
                     "The brief: " + (run.briefTask.isEmpty ? (run.goal.isEmpty ? run.request : run.goal) : run.briefTask)]
        if !run.steps.isEmpty {
            lines.append((run.sliced ? "Slices, in order:\n" : "Steps, in order:\n") + run.steps.enumerated().map { index, step in
                "- " + (run.sliced ? "Slice \(index). " : "Step \(index + 1). ") + step.action
            }.joined(separator: "\n"))
        }
        if !run.outOfScope.isEmpty {
            lines.append("Out of scope:\n" + run.outOfScope.map { "- " + $0 }.joined(separator: "\n"))
        }
        if let pair = saidVersusBuilt(run, changed: changed) {
            func names(_ mark: String) -> [String] {
                pair.built.nodes.filter { $0.change == mark }.map(\.label)
            }
            let done = names("changed"), missed = names("same"), extra = names("added")
            lines.append("Said versus built, from git (the run's card draws it):"
                + (done.isEmpty ? "" : "\n- Planned and changed: " + done.joined(separator: ", "))
                + (missed.isEmpty ? "" : "\n- Planned and not changed: " + missed.joined(separator: ", "))
                + (extra.isEmpty ? "" : "\n- Changed and not planned: " + extra.joined(separator: ", ")))
        }
        return lines.joined(separator: "\n\n")
    }

    /// States "Plan" and "Built". `nil` with no pair.
    public static func writeSaidVersusBuilt(_ run: AgentRunSession, back: AgentRunBack, id: String,
                                            add: (String, String) -> Void) -> String? {
        guard let pair = saidVersusBuilt(run, back: back) else { return nil }
        let plan = pair.plan.write(id + "_plan", add: add)
        let built = pair.built.write(id + "_built", add: add)
        add(id, "Variants(\(OpenUILang.string("What the plan named, and what the run changed")), "
            + "[\(OpenUILang.string("Plan")), \(OpenUILang.string("Built"))], [\(plan), \(built)])")
        return id
    }
}
