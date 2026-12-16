import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Whiteboard

/// Registry → coordinator → plan → one atomic batch.
public struct CanvasDrawer: CanvasDrawing {
    private let registry: CanvasCoordinatorRegistry
    private let boardID: UUID?
    private let layout: any LayoutEngine
    private let repoPath: String
    private let graph: any CodeGraphQuerying
    /// The journal author for this drawer's writes when not "model" (e.g. "collaboration").
    private let journalAuthor: String?

    /// An expand runs up to three graph queries, so this stays short; `--head` queries take ~3 s
    /// and 4 s allows a cold cache without allowing a hang.
    public static let graphIdleTimeout: TimeInterval = 4

    public init(
        registry: CanvasCoordinatorRegistry,
        boardID: UUID?,
        repoPath: String = FileManager.default.currentDirectoryPath,
        layout: any LayoutEngine = LayeredLayout(),
        graph: any CodeGraphQuerying,
        journalAuthor: String? = nil
    ) {
        self.registry = registry; self.boardID = boardID; self.layout = layout
        self.repoPath = repoPath; self.graph = graph; self.journalAuthor = journalAuthor
    }

    private func stamped(_ writes: [CanvasWrite]) -> [CanvasWrite] {
        guard let journalAuthor else { return writes }
        return writes.map { write in
            var next = write
            next.journalAuthor = journalAuthor
            return next
        }
    }

    public func draw(_ operations: [DrawOperation], cancellation: CancelToken?) async -> DrawOutcome {
        await draw(operations, allowingClear: false, cancellation: cancellation)
    }

    public func draw(_ operations: [DrawOperation], allowingClear: Bool,
                     cancellation: CancelToken? = nil) async -> DrawOutcome {
        let safeOperations = allowingClear ? operations : operations.filter { $0.op != DrawOperation.clear }
        let deniedClear = !allowingClear && safeOperations.count != operations.count
        guard !safeOperations.isEmpty else {
            return DrawOutcome(
                sentence: deniedClear
                    ? "I kept the existing diagram; ask me to clear it explicitly if you want to replace it."
                    : "Nothing to draw.",
                wrote: false)
        }
        let nestOps = safeOperations.filter { Self.nestOps.contains($0.op) }
        guard !nestOps.isEmpty else {
            return await apply(safeOperations, expansions: [], mixed: true, deniedClear: deniedClear)
        }

        // The graph is a subprocess: ask it between main-actor hops so the document is not held across it.
        guard let targets = await MainActor.run(body: { targets(for: nestOps) }) else {
            return DrawOutcome(sentence: Self.noCanvas, wrote: false)
        }
        var expansions: [Expansion] = []
        for target in targets {
            switch target {
            case let .settled(expansion): expansions.append(expansion)
            case let .ready(id, label):
                expansions.append(await expand(id: id, label: label, cancellation: cancellation))
            }
        }
        // A cancel ends the whole batch: the model was already told "nothing was drawn".
        if cancellation?.isCancelled == true {
            Trace.line("draw: abandoned after cancel ops=\(operations.count) writes=0")
            return DrawOutcome(sentence: Self.interruptedSentence, wrote: false)
        }
        let rest = safeOperations.filter { !Self.nestOps.contains($0.op) }
        return await apply(rest + expansions.flatMap(\.operations), expansions: expansions,
                           mixed: !rest.isEmpty, deniedClear: deniedClear)
    }

    static let nestOps: Set<String> = [DrawOperation.expand, DrawOperation.collapse]

    /// Ids named only in `paint` or `move`. Walk steps pin every element with `move`, so a pin does
    /// not count as naming.
    static func paintedOnly(_ operations: [DrawOperation]) -> Set<String> {
        let painted = Set(operations.filter { $0.op == DrawOperation.paint }.compactMap(\.id))
        guard !painted.isEmpty else { return [] }
        let quiet: Set<String> = [DrawOperation.paint, DrawOperation.move]
        let moved = Set(operations.filter { $0.op == DrawOperation.move }.compactMap(\.id))
        var named = Set<String>()
        for operation in operations where !quiet.contains(operation.op) {
            for id in [operation.id, operation.from, operation.to] { if let id { named.insert(id) } }
        }
        return painted.union(moved).subtracting(named)
    }

    /// A move/restyle/relabel-only batch (a walk beat) lights only the named elements. `nil` when it draws or deletes.
    static func changedOnly(_ operations: [DrawOperation]) -> [String]? {
        let kinds: Set<String> = [DrawOperation.move, DrawOperation.restyle, DrawOperation.update]
        guard !operations.isEmpty, operations.allSatisfy({ kinds.contains($0.op) }) else { return nil }
        var seen = Set<String>()
        // A step's title relabel is not what the beat is about.
        let moved = operations.filter { $0.op != DrawOperation.update }
        let ids = (moved.isEmpty ? operations : moved).compactMap(\.id).filter { seen.insert($0).inserted }
        return ids.isEmpty ? nil : ids
    }

    /// While a walk holds the camera, a step lights what it creates or restyles to a walk state;
    /// else what it moves; else what it relabels. A neighbour the layout shifted is never lit.
    static func walkLit(_ operations: [DrawOperation], writes: [CanvasWrite]) -> [String] {
        var seen = Set<String>()
        var created: [String] = []
        for write in writes {
            if case let .create(object) = write.op, object.kind != .island, seen.insert(object.id).inserted {
                created.append(object.id)
            }
        }
        func named(_ op: String, where keep: (DrawOperation) -> Bool = { _ in true }) -> [String] {
            operations.filter { $0.op == op && keep($0) }.compactMap(\.id).filter { seen.insert($0).inserted }
        }
        let restyled = named(DrawOperation.restyle) { $0.style != WalkStyle.normal.rawValue }
        if !created.isEmpty || !restyled.isEmpty { return created + restyled }
        let moved = named(DrawOperation.move)
        if !moved.isEmpty { return moved }
        return named(DrawOperation.update)
    }

    private static let noCanvas = "No canvas is open for this board, so nothing was drawn."

    private func apply(_ operations: [DrawOperation], expansions: [Expansion], mixed: Bool,
                       deniedClear: Bool = false) async -> DrawOutcome {
        guard !operations.isEmpty || !expansions.isEmpty else {
            return DrawOutcome(sentence: "Nothing to draw.", wrote: false)
        }
        return await MainActor.run {
            let boardTag = boardID.map { String($0.uuidString.prefix(8)) } ?? "none"
            let coordinator = boardID.flatMap { registry.coordinator(for: $0) }
            Trace.line(
                "draw: board=\(boardTag) coordinator=\(coordinator == nil ? "none" : "found")"
                    + " registry=\(registry.registeredCount()) registered"
            )
            guard let coordinator else {
                return DrawOutcome(sentence: Self.noCanvas, wrote: false)
            }
            var plan = DrawPlanner.plan(operations, in: coordinator.document, layout: layout)
            if !plan.skipped.isEmpty {
                Trace.line("draw: skipped \(plan.skipped.joined(separator: "; "))")
            }
            if plan.writes.isEmpty {
                // The model must hear why an expand was refused, not only that nothing was drawn.
                if let refusal = Self.sentence(expansions: expansions, drawn: nil, mixed: mixed) {
                    return DrawOutcome(sentence: refusal, wrote: false)
                }
                // Nothing to write: either a named failure or an already-satisfied (idempotent) batch, which is not a failure.
                guard !plan.skipped.isEmpty else {
                    return DrawOutcome(sentence: "Already on the canvas; nothing changed.", wrote: false)
                }
                return DrawOutcome(
                    sentence: "I couldn't extend that diagram correctly, so I kept the existing version.",
                    wrote: false)
            }
            // Scroll to the expanded/collapsed node, never its children. `nil` lets the coordinator focus what it created.
            let expanded = expansions.compactMap(\.focusID)
            // An element the batch only paints is not lit.
            let paintedOnly = expanded.isEmpty ? Self.paintedOnly(operations) : []
            let changedOnly = expanded.isEmpty && paintedOnly.isEmpty ? Self.changedOnly(operations) : nil
            let walking = coordinator.walkHoldsCamera
            func focus(_ writes: [CanvasWrite]) -> [String]? {
                guard expanded.isEmpty else { return expanded }
                if walking { return Self.walkLit(operations, writes: writes) }
                if let changedOnly { return changedOnly }
                guard !paintedOnly.isEmpty else { return nil }
                var seen = Set<String>()
                let lit = writes.compactMap { write -> String? in
                    switch write.op {
                    case let .create(object):
                        guard object.kind != .island, seen.insert(object.id).inserted else { return nil }
                        return object.id
                    case let .update(object):
                        guard object.kind != .island, !paintedOnly.contains(object.id),
                              seen.insert(object.id).inserted else { return nil }
                        return object.id
                    case .delete:
                        return nil
                    }
                }
                Trace.line("draw: painted only, not lit=\(paintedOnly.sorted().joined(separator: ","))"
                           + " lit=\(lit.joined(separator: ","))")
                return lit
            }
            var result = coordinator.applyModelWriteBatch(stamped(plan.writes), focus: focus(plan.writes))
            var stale = false
            if case .stale = result {
                // Re-ground once; a second stale means something writes faster than we can read.
                stale = true
                plan = DrawPlanner.plan(operations, in: coordinator.document, layout: layout)
                result = coordinator.applyModelWriteBatch(stamped(plan.writes), focus: focus(plan.writes))
            }
            let nodeCount = coordinator.document.objects.values.filter { $0.kind == .node }.count
            let edgeCount = coordinator.document.objects.values.filter { $0.kind == .edge }.count
            Trace.line(
                "draw: applied writes=\(plan.writes.count) stale=\(stale)"
                    + " document nodes=\(nodeCount) edges=\(edgeCount)"
            )
            guard case .applied = result else {
                return DrawOutcome(sentence: "The canvas changed while drawing; nothing was drawn. Try again.", wrote: false)
            }
            if plan.created > 0 {
                ProductEvents.capture("diagram_drawn", [
                    "author": .string(journalAuthor ?? "model"),
                    "nodes_created": .int(plan.created),
                    "board_id": .string(boardID?.uuidString ?? "none"),
                ])
            }
            let drawn = Self.sentence(for: plan, operations: operations)
            // A batch whose only writes came from a collapse or re-show must not get a "Drew ." prefix.
            let counted = plan.created + plan.updated + plan.connected + plan.deleted > 0
            let base = Self.sentence(expansions: expansions, drawn: counted ? drawn : nil, mixed: mixed) ?? drawn
            let sentence = base + (deniedClear
                ? " I kept the existing diagram because you did not ask to clear it."
                : "")
            return DrawOutcome(sentence: sentence, wrote: true)
        }
    }

    static func sentence(for plan: DrawPlan, operations: [DrawOperation]) -> String {
        let nodeNames = operations
            .filter { $0.op == DrawOperation.createNode }
            .compactMap(\.label)
            .filter { !$0.isEmpty }
        let names = nodeNames.prefix(4).joined(separator: ", ")
        var text: String
        if !names.isEmpty {
            text = "The diagram now shows \(names)."
        } else if plan.deleted > 0 {
            text = plan.clearedBoard ? "The previous diagram was replaced." : "The diagram was updated."
        } else {
            text = "The diagram was updated."
        }
        if !plan.skipped.isEmpty {
            let onlyRelationships = plan.skipped.allSatisfy { $0.hasPrefix("connect") }
            text += onlyRelationships
                ? " Some relationships could not be drawn."
                : " Some parts could not be drawn."
        }
        return text
    }

    // MARK: - expand and collapse

    /// A refusal is an `Expansion` with no ops and a reason: "nothing happened" with no reason makes the model retry.
    private struct Expansion {
        let operations: [DrawOperation]
        let sentence: String
        /// True only for a first expand, whose children are new nodes in the counted sentence.
        let countedInDrawn: Bool
        let focusID: String?
    }

    /// Every `collapse` is settled here: the document alone can answer it.
    private enum Target {
        case ready(id: String, label: String)
        case settled(Expansion)
    }

    /// A nest-only batch says where the children went ("Drew 3 parts inside AuthService.").
    private static func sentence(expansions: [Expansion], drawn: String?, mixed: Bool) -> String? {
        guard !expansions.isEmpty else { return nil }
        guard mixed else { return expansions.map(\.sentence).joined(separator: " ") }
        let uncounted = expansions.filter { !$0.countedInDrawn }.map(\.sentence)
        guard !uncounted.isEmpty else { return drawn }
        return ([drawn].compactMap { $0 } + uncounted).joined(separator: " ")
    }

    @MainActor
    private func targets(for ops: [DrawOperation]) -> [Target]? {
        guard let coordinator = boardID.flatMap({ registry.coordinator(for: $0) }) else { return nil }
        let document = coordinator.document
        return ops.map { op -> Target in
            let collapsing = op.op == DrawOperation.collapse
            guard let id = op.id, !id.isEmpty else {
                return .settled(Self.refusal(
                    op: op.op, id: "", label: "", outcome: "malformed",
                    sentence: "\(op.op) needs the id of a node on the canvas."
                ))
            }
            guard let object = document[id], object.kind == .node else {
                let verb = collapsing ? "collapse \(id)" : "see inside \(id)"
                return .settled(Self.refusal(
                    op: op.op, id: id, label: "", outcome: "unknown",
                    sentence: "I can't \(verb): there is no node with that id on the canvas."
                ))
            }
            let label = object.label ?? id
            let inside = Self.descendants(of: id, in: document)
            let shown = inside.filter { !$0.hidden }
            let hidden = inside.filter(\.hidden)

            if collapsing {
                guard !shown.isEmpty else {
                    // The model must tell "expand first" apart from "already as you want it".
                    let sentence = hidden.isEmpty
                        ? "\(label) has nothing inside it to hide."
                        : "\(label) is already collapsed."
                    return .settled(Self.refusal(op: op.op, id: id, label: label,
                                                 outcome: hidden.isEmpty ? "none" : "already",
                                                 sentence: sentence))
                }
                Trace.line("draw: collapse id=\(id) hidden=\(shown.count)")
                return .settled(Expansion(
                    operations: [op],
                    sentence: "Collapsed the details inside \(label).",
                    countedInDrawn: false, focusID: id
                ))
            }

            // Re-showing collapsed children is a flag, not a graph query: a query costs a round trip and may answer differently.
            if shown.isEmpty, !hidden.isEmpty {
                Trace.line("draw: expand id=\(id) label=\"\(label)\" outcome=shown(\(hidden.count))")
                return .settled(Expansion(
                    operations: [op],
                    sentence: "Showed the details inside \(label) again.",
                    countedInDrawn: false, focusID: id
                ))
            }
            // Already a container: a second answer to a question already on screen is noise.
            guard !shown.contains(where: { $0.kind == .node }) else {
                return .settled(Self.refusal(op: op.op, id: id, label: label, outcome: "already",
                                             sentence: "\(label) is already expanded."))
            }
            return .ready(id: id, label: label)
        }
    }

    @MainActor
    private static func descendants(of id: String, in document: CanvasDocument) -> [CanvasObject] {
        var out: [CanvasObject] = []
        var frontier = [id]
        var seen: Set<String> = [id]
        while let next = frontier.popLast() {
            for child in document.objects.values.filter({ $0.parentID == next && $0.id != next })
            where seen.insert(child.id).inserted {
                out.append(child)
                frontier.append(child.id)
            }
        }
        return out
    }

    private static func parts(_ n: Int) -> String { n == 1 ? "part" : "parts" }

    /// Nothing here comes from anywhere but the graph.
    private func expand(id: String, label: String, cancellation: CancelToken?) async -> Expansion {
        switch await graph.resolve(label: label, cwd: repoPath, cancellation: cancellation) {
        case let .failure(reason):
            return Self.declined(reason, id: id, label: label)
        case .success(.none):
            return Self.refusal(
                op: DrawOperation.expand, id: id, label: label, outcome: "none",
                sentence: "I can't see inside \(label): no symbol named \(label) in the graph."
            )
        case let .success(.ambiguous(matches)):
            // Ambiguous candidates share a name, so they are named by file. Three at most: this is spoken.
            let files = matches.prefix(3).map { URL(fileURLWithPath: $0.file).lastPathComponent }
            return Self.refusal(
                op: DrawOperation.expand, id: id, label: label, outcome: "ambiguous",
                sentence: "I can't see inside \(label): several symbols are called \(label) "
                    + "(\(files.joined(separator: ", "))); say which."
            )
        case let .success(.one(symbol)):
            switch await graph.neighbors(symbol: symbol.symbol, cwd: repoPath, cancellation: cancellation) {
            case let .failure(reason):
                return Self.declined(reason, id: id, label: label)
            case let .success(nodes):
                let children = Self.children(of: nodes, around: symbol.symbol)
                guard !children.isEmpty else {
                    return Self.refusal(
                        op: DrawOperation.expand, id: id, label: label, outcome: "none",
                        sentence: "I can't see inside \(label): the graph shows nothing inside it."
                    )
                }
                // No `connect` ops: `GraphNode` relations are to the asked symbol only, so edges
                // among children would be guessed.
                let operations = children.map {
                    DrawOperation(op: DrawOperation.createNode, id: "\(id)/\($0.symbol)",
                                  label: $0.symbol, parent: id)
                }
                Trace.line("draw: expand id=\(id) label=\"\(label)\" outcome=drawn(\(operations.count))")
                return Expansion(
                    operations: operations,
                    sentence: "The diagram now shows the parts inside \(label).",
                    countedInDrawn: true, focusID: id
                )
            }
        }
    }

    /// A cancel is not a failure and is not worded as one.
    private static func declined(_ reason: GraphUnavailable, id: String, label: String) -> Expansion {
        guard reason != .cancelled else {
            return refusal(op: DrawOperation.expand, id: id, label: label,
                           outcome: "cancelled", sentence: interruptedSentence)
        }
        return refusal(
            op: DrawOperation.expand, id: id, label: label, outcome: "unavailable",
            sentence: "The code graph isn't available here, so I won't guess at what's inside \(label)."
        )
    }

    public static let interruptedSentence = "The drawing was interrupted; nothing was drawn."

    private static func refusal(op: String, id: String, label: String, outcome: String, sentence: String) -> Expansion {
        Trace.line("draw: \(op) id=\(id) label=\"\(label)\" outcome=\(outcome)")
        return Expansion(operations: [], sentence: sentence, countedInDrawn: false, focusID: nil)
    }

    /// These rank first: members are a node's inside; a call is only something it reaches.
    static let memberRelations: Set<String> = ["member", "contains", "defines", "has_member"]

    /// Members, then callees, then callers (`<relation>_by`). Twelve at most.
    static func children(of nodes: [GraphNode], around symbol: String, limit: Int = 12) -> [GraphNode] {
        var seen: Set<String> = [symbol]
        var unique: [GraphNode] = []
        for node in nodes where !node.symbol.isEmpty && node.symbol != "?" {
            if seen.insert(node.symbol).inserted { unique.append(node) }
        }
        return unique.enumerated()
            // Ties break on the graph's order: `sorted` is not stable, and the same question must draw the same diagram.
            .sorted { (Self.rank($0.element.relation), $0.offset) < (Self.rank($1.element.relation), $1.offset) }
            .prefix(limit)
            .map(\.element)
    }

    static func rank(_ relation: String) -> Int {
        let name = relation.lowercased()
        if memberRelations.contains(name) { return 0 }
        return name.hasSuffix("_by") ? 2 : 1
    }
}
