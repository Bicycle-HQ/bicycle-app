import Base
import Foundation

/// The model emits structure; this decides geometry. `placed` frames are input, never returned, so
/// a user's drag survives.
public protocol LayoutEngine: Sendable {
    func place(unplaced: [CanvasObject], placed: [CanvasObject],
               edges: [CanvasObject.EdgePayload]) -> [String: BoardRect]
}

public enum LayoutMetrics {
    public static let nodeSize = BoardSize(width: 180, height: 64)
    /// The height is a floor; the real height comes from the wrapped label (`noteSize(for:)`).
    public static let noteSize = BoardSize(width: 200, height: 48)
    public static let notePadding: Double = 12
    public static let hGap: Double = 40
    public static let noteGap: Double = 12
    /// Room for the connector between a node and its note.
    public static let noteSideGap: Double = 32
    /// A gap that a labelled edge crosses can be wider: see `rowGap(forEdgeLabel:)`.
    public static let vGap: Double = 80
    public static let origin = BoardPoint(x: 80, y: 80)
    /// Top-level boxes with no edge wrap past this width, so a walk's places fit at a readable zoom.
    public static let looseRowWidth: Double = 1200
    public static let looseLineGap: Double = 40
    /// A node whose `parentID` names another node is drawn inside it, inset by this on every side.
    public static let containerPadding: Double = 24
    /// The floor under a container's label band; see `labelBand(for:)`.
    public static let containerLabelBand: Double = 30

    /// Grows with a wrapped label. Layout and renderer both read this, so they agree where content starts.
    public static func labelBand(for label: String?) -> Double {
        guard let label, !label.isEmpty else { return containerLabelBand }
        return labelBand(lines: ElementMapping.wrapLabel(label).count)
    }

    /// Label + mask padding + `minVisibleEnd` each side + binding gaps: 107pt for one line. Unlabelled gaps stay `vGap`.
    public static func rowGap(forEdgeLabel label: String?) -> Double {
        guard let label, !label.isEmpty else { return vGap }
        let lines = Double(label.split(separator: "\n", omittingEmptySubsequences: false).count)
        let need = lines * Double(ElementMapping.labelHeight) + 2 * EdgeRouter.labelMaskPadding
            + 2 * EdgeRouter.minVisibleEnd + 2 * Double(ElementMapping.bindingGap)
        return max(vGap, need)
    }

    /// Children need twice the label room, since label midpoints are half as far apart.
    /// `BoardRefit` passes the older `labelSeparation` so a saved board does not move.
    public static func siblingSpacing(_ a: String, _ b: String) -> Double {
        siblingSpacing(a, b, separation: EdgeRouter.labelRowSeparation)
    }
    static func siblingSpacing(_ a: String, _ b: String, separation: Double) -> Double {
        Double(ElementMapping.labelWidth(a) + ElementMapping.labelWidth(b)) + 2 * separation
    }

    /// Not what the person drew, not a walk's packed slots, not a token or item (sized by `DrawPlanner`).
    static func isSizedToLabel(_ object: CanvasObject, parent: CanvasObject?) -> Bool {
        (object.kind == .node || object.kind == .note) && object.style.geometry == nil && !object.createdByPerson
            && !WalkLayout.isContainer(object) && !WalkLayout.isContainer(parent)
            && object.style.shape != DrawPlanner.tokenShape && object.style.shape != DrawPlanner.itemShape
    }

    /// Never less than the default, so a one-line rectangle keeps it.
    public static func fittedSize(for object: CanvasObject) -> BoardSize {
        switch object.kind {
        case .note:
            return noteSize(for: object.label)
        case .node:
            switch object.style.shape {
            case DrawPlanner.decisionShape: return decisionSize(for: object.label)
            case DrawPlanner.tokenShape, DrawPlanner.itemShape: return nodeSize // Sized by `DrawPlanner`.
            default: return boxSize(for: object.label, floor: nodeSize)
            }
        default:
            return nodeSize
        }
    }

    /// A word longer than the wrap budget widens the box instead of spilling out.
    private static func boxSize(for label: String?, floor: BoardSize, kind: CanvasObject.Kind = .node) -> BoardSize {
        let lines = ElementMapping.wrapLabel(label ?? "", for: kind)
        let longest = lines.map(ElementMapping.labelWidth).max() ?? 0
        let inset = Double(2 * ElementMapping.labelInset)
        return BoardSize(width: max(floor.width, Double(longest).rounded(.up) + inset),
                      height: max(floor.height, Double(lines.count) * Double(ElementMapping.labelHeight) + 2 * notePadding))
    }

    /// Tries every wrap and minimises max(width, 2 * height), area breaking ties. One line needs
    /// 70pt: Excalidraw grows a 64pt diamond to 70 on redraw.
    public static func decisionSize(for label: String?) -> BoardSize {
        let floor = BoardSize(width: nodeSize.width,
                           height: ElementMapping.diamondSize(holding: BoardSize(width: 0, height: ElementMapping.labelHeight)).height)
        let narrowest = ElementMapping.diamondTextWidth(in: Double(floor.width))
        var best = floor
        var bestMeasure = (Double.infinity, Double.infinity)
        for budget in stride(from: narrowest, through: ElementMapping.labelMaxLineWidth, by: 4) {
            let lines = ElementMapping.wrapLabel(label ?? "", maxWidth: budget)
            let text = BoardSize(width: lines.map(ElementMapping.labelWidth).max() ?? 0,
                              height: Double(lines.count) * ElementMapping.labelHeight)
            let held = ElementMapping.diamondSize(holding: text)
            let size = BoardSize(width: max(floor.width, held.width), height: max(floor.height, held.height))
            let measure = (max(size.width, 2 * size.height), size.width * size.height)
            if measure < bestMeasure { (best, bestMeasure) = (size, measure) }
        }
        return best
    }

    /// The renderer wraps with the same `ElementMapping.wrapLabel(_:for: .note)`, so text cannot spill out.
    public static func noteSize(for label: String?) -> BoardSize {
        boxSize(for: label, floor: noteSize, kind: .note)
    }

    public static func labelBand(lines: Int) -> Double {
        max(containerLabelBand, Double(lines) * Double(ElementMapping.labelHeight)
            + Double(ElementMapping.boundTextPadding))
    }
}

/// Layered top-down layout, deterministic: rank is the longest path, rows ordered by mean parent x
/// then id. Nested children lay out inside their parent; a note sits right of its node.
public struct LayeredLayout: LayoutEngine {
    public init() {}

    public func place(unplaced: [CanvasObject], placed: [CanvasObject],
                      edges: [CanvasObject.EdgePayload]) -> [String: BoardRect] {
        var placedFrames: [String: BoardRect] = Dictionary(uniqueKeysWithValues: placed.map { ($0.id, $0.frame) })
        var out: [String: BoardRect] = [:]

        let notes = unplaced.filter { $0.kind == .note && $0.parentID != nil }
        let rest = unplaced.filter { !($0.kind == .note && $0.parentID != nil) }

        var noteSizes: [String: BoardSize] = [:]
        var reserve: [String: BoardSize] = [:]
        for note in notes {
            let size = LayoutMetrics.noteSize(for: note.label)
            noteSizes[note.id] = size
            let current = reserve[note.parentID!] ?? .zero
            reserve[note.parentID!] = BoardSize(
                width: max(current.width, size.width),
                height: current == .zero ? size.height : current.height + LayoutMetrics.noteGap + size.height)
        }

        let nesting = Self.Nesting(unplaced: rest, placed: placed)
        let ranked = rest.filter { !nesting.isNested($0.id) }

        // An existing container gaining a child grows from its own origin; it never pushes placed neighbours.
        let growing = nesting.growingRoots(fresh: Set(rest.map(\.id)))
        var laidWithRoom = Set<String>()
        var occupied: [BoardRect] = placed.filter { !growing.contains($0.id) }.map(\.frame)
        for id in growing.sorted() {
            guard let container = nesting.objectsByID[id], let old = placedFrames[id] else { continue }
            let (size, inner) = Self.measure(container, nesting: nesting, edges: edges, reserve: reserve)
            // Never smaller: a container the user widened keeps its room.
            let grown = BoardRect(origin: old.origin,
                               size: BoardSize(width: max(size.width, old.width),
                                            height: max(size.height, old.height)))
            occupied.append(grown)
            placedFrames[id] = grown
            // Returned only when changed: an unchanged placed frame is input.
            if grown != old { out[id] = grown }
            for (childID, relative) in inner.sorted(by: { $0.key < $1.key }) {
                let absolute = relative.offsetBy(dx: grown.minX, dy: grown.minY)
                out[childID] = absolute
                placedFrames[childID] = absolute
                laidWithRoom.insert(childID)
            }
        }

        var sizes: [String: BoardSize] = [:]
        var descendants: [String: [String: BoardRect]] = [:]
        for object in ranked {
            let (size, inner) = Self.measure(object, nesting: nesting, edges: edges, reserve: reserve)
            sizes[object.id] = size
            if !inner.isEmpty { descendants[object.id] = inner }
        }

        let laid = Self.layered(
            objects: ranked, sizes: sizes, edges: edges,
            rankIDs: Set(ranked.map(\.id)).union(placed.map(\.id)),
            origin: LayoutMetrics.origin, reserve: reserve,
            wrapLooseAt: LayoutMetrics.looseRowWidth,
            occupied: &occupied, frames: &placedFrames
        )
        for id in laid.keys.sorted() {
            let frame = laid[id]!
            out[id] = frame
            laidWithRoom.insert(id)
            for (childID, relative) in (descendants[id] ?? [:]).sorted(by: { $0.key < $1.key }) {
                let absolute = relative.offsetBy(dx: frame.minX, dy: frame.minY)
                out[childID] = absolute
                placedFrames[childID] = absolute
                occupied.append(absolute)
                laidWithRoom.insert(childID)
            }
        }

        // A note beside an anchor already on the canvas slides right until clear.
        var stackBottom: [String: Double] = [:]
        for note in notes.sorted(by: { $0.id < $1.id }) {
            let anchorID = note.parentID!
            let anchor = placedFrames[anchorID] ?? BoardRect(origin: LayoutMetrics.origin, size: LayoutMetrics.nodeSize)
            let top = stackBottom[anchorID].map { $0 + LayoutMetrics.noteGap } ?? anchor.minY
            var frame = BoardRect(origin: BoardPoint(x: anchor.maxX + LayoutMetrics.noteSideGap, y: top),
                               size: noteSizes[note.id] ?? LayoutMetrics.noteSize)
            if !laidWithRoom.contains(anchorID) {
                frame = Self.slideRight(frame, avoiding: occupied)
            }
            stackBottom[anchorID] = frame.maxY
            occupied.append(frame)
            placedFrames[note.id] = frame
            out[note.id] = frame
        }
        return out
    }

    // MARK: - Nesting

    /// A `parentID` nests only when it names a visible `.node`; anything else stays top-level.
    struct Nesting {
        let objectsByID: [String: CanvasObject]
        /// Placed children count, so a growing container does not lay old children over new ones.
        let childrenOf: [String: [CanvasObject]]
        private let nested: Set<String>
        private let parentByID: [String: String]

        init(unplaced: [CanvasObject], placed: [CanvasObject]) {
            var objectsByID: [String: CanvasObject] = [:]
            for object in placed { objectsByID[object.id] = object }
            for object in unplaced { objectsByID[object.id] = object }
            self.objectsByID = objectsByID

            // Notes are not nested; a note's `parentID` is its anchor.
            let candidates = (unplaced + placed).filter { $0.kind == .node }
            var parentByID: [String: String] = [:]
            for object in candidates {
                guard let parent = object.parentID, parent != object.id,
                      objectsByID[parent]?.kind == .node else { continue }
                parentByID[object.id] = parent
            }
            let cyclic = Self.cyclic(parentByID)

            var childrenOf: [String: [CanvasObject]] = [:]
            var nested = Set<String>()
            for object in candidates.sorted(by: { $0.id < $1.id }) {
                guard let parent = parentByID[object.id], !cyclic.contains(object.id) else { continue }
                childrenOf[parent, default: []].append(object)
                nested.insert(object.id)
            }
            self.childrenOf = childrenOf
            self.nested = nested
            self.parentByID = parentByID.filter { !cyclic.contains($0.key) }
        }

        func isNested(_ id: String) -> Bool { nested.contains(id) }

        /// Only the outermost: laying an inner container out twice misplaces it.
        func growingRoots(fresh: Set<String>) -> Set<String> {
            var roots = Set<String>()
            for id in fresh where nested.contains(id) {
                var cursor = id
                while let parent = parentByID[cursor] { cursor = parent }
                if !fresh.contains(cursor) { roots.insert(cursor) }
            }
            return roots
        }

        /// Laid out at the top level instead of recursing forever.
        private static func cyclic(_ parentByID: [String: String]) -> Set<String> {
            var bad = Set<String>()
            for start in parentByID.keys {
                var seen: Set<String> = [start]
                var cursor = parentByID[start]
                while let id = cursor {
                    if !seen.insert(id).inserted { bad.insert(start); break }
                    cursor = parentByID[id]
                }
            }
            return bad
        }
    }

    /// A container lays its children out over the edges among those siblings only, inset by padding and its label band.
    static func measure(
        _ object: CanvasObject, nesting: Nesting, edges: [CanvasObject.EdgePayload],
        reserve: [String: BoardSize] = [:]
    ) -> (size: BoardSize, descendants: [String: BoardRect]) {
        // A frame with a width was sized by someone, so it is a floor; only a fresh object fits its
        // label.
        let floor = object.frame.width == 0 ? LayoutMetrics.fittedSize(for: object) : LayoutMetrics.nodeSize
        let ownSize = BoardSize(width: max(object.frame.width, floor.width),
                             height: max(object.frame.height, floor.height))
        let children = nesting.childrenOf[object.id] ?? []
        guard !children.isEmpty else { return (ownSize, [:]) }

        var childSizes: [String: BoardSize] = [:]
        var grandchildren: [String: [String: BoardRect]] = [:]
        for child in children {
            let (size, inner) = measure(child, nesting: nesting, edges: edges, reserve: reserve)
            childSizes[child.id] = size
            if !inner.isEmpty { grandchildren[child.id] = inner }
        }

        let siblingIDs = Set(children.map(\.id))
        let siblingEdges = edges.filter { siblingIDs.contains($0.from) && siblingIDs.contains($0.to) }
        let contentOrigin = BoardPoint(x: LayoutMetrics.containerPadding,
                                    y: LayoutMetrics.labelBand(for: object.label) + LayoutMetrics.containerPadding)
        var occupied: [BoardRect] = []
        var frames: [String: BoardRect] = [:]
        let laid = layered(objects: children, sizes: childSizes, edges: siblingEdges,
                           rankIDs: siblingIDs, origin: contentOrigin, reserve: reserve,
                           occupied: &occupied, frames: &frames)

        var descendants: [String: BoardRect] = [:]
        for (id, frame) in laid {
            descendants[id] = frame
            for (deeperID, deeper) in grandchildren[id] ?? [:] {
                descendants[deeperID] = deeper.offsetBy(dx: frame.minX, dy: frame.minY)
            }
        }
        // A child's notes hang inside the container too.
        let footprints = laid.map { footprint($0.value, reserve: reserve[$0.key]) }
        let size = BoardSize(
            width: max((footprints.map(\.maxX).max() ?? contentOrigin.x) + LayoutMetrics.containerPadding,
                       ownSize.width),
            height: max((footprints.map(\.maxY).max() ?? contentOrigin.y) + LayoutMetrics.containerPadding,
                        ownSize.height)
        )
        return (size, descendants)
    }

    /// Shared by the top level and every container's interior. `frames` is input and output.
    static func layered(
        objects: [CanvasObject],
        sizes: [String: BoardSize],
        edges: [CanvasObject.EdgePayload],
        rankIDs: Set<String>,
        origin: BoardPoint,
        reserve: [String: BoardSize] = [:],
        wrapLooseAt: Double? = nil,
        occupied: inout [BoardRect],
        frames: inout [String: BoardRect]
    ) -> [String: BoardRect] {
        var out: [String: BoardRect] = [:]
        let linked = Set(edges.flatMap { [$0.from, $0.to] })
        let creation = Dictionary(objects.enumerated().map { ($0.element.id, $0.offset) },
                                  uniquingKeysWith: { first, _ in first })
        // A back edge is not a parent: a loop's head would otherwise sit under its own tail.
        let forward = Self.forwardEdges(ids: rankIDs, edges: edges)
        let ranks = Self.ranks(ids: rankIDs, forwardEdges: forward)
        let parents = Self.parents(edges: forward)
        let rows = Dictionary(grouping: objects, by: { ranks[$0.id] ?? 0 })
        // Keyed by the edge's two ends. Two edges between one pair keep the label that needs the
        // most room each way.
        var labels: [EdgeEnds: (tallest: String, widest: String)] = [:]
        for edge in edges {
            guard let label = edge.edgeLabel, !label.isEmpty else { continue }
            let ends = EdgeEnds(from: edge.from, to: edge.to)
            guard let known = labels[ends] else { labels[ends] = (label, label); continue }
            labels[ends] = (
                LayoutMetrics.rowGap(forEdgeLabel: label) > LayoutMetrics.rowGap(forEdgeLabel: known.tallest) ? label : known.tallest,
                ElementMapping.labelWidth(label) > ElementMapping.labelWidth(known.widest) ? label : known.widest
            )
        }
        var gapAbove: [Int: Double] = [:]
        for edge in forward where labels[EdgeEnds(from: edge.from, to: edge.to)] != nil {
            guard let from = ranks[edge.from], let to = ranks[edge.to], to > from else { continue }
            for rank in (from + 1)...to {
                gapAbove[rank] = max(gapAbove[rank] ?? LayoutMetrics.vGap, LayoutMetrics.rowGap(forEdgeLabel: edge.edgeLabel))
            }
        }
        func gap(above rank: Int) -> Double { gapAbove[rank] ?? LayoutMetrics.vGap }
        /// So a rank below a row of grown containers clears them.
        var rowMaxY: [Int: Double] = [:]
        var footprints: [String: BoardRect] = [:]

        for rank in rows.keys.sorted() {
            let row = rows[rank]!.sorted { lhs, rhs in
                let lx = Self.meanParentX(of: lhs.id, parents: parents, frames: frames)
                let rx = Self.meanParentX(of: rhs.id, parents: parents, frames: frames)
                if lx != rx { return (lx ?? .greatestFiniteMagnitude) < (rx ?? .greatestFiniteMagnitude) }
                // Boxes with no edge keep creation order; sorting by id put "b10" before "b2".
                if !linked.contains(lhs.id), !linked.contains(rhs.id),
                   let left = creation[lhs.id], let right = creation[rhs.id], left != right {
                    return left < right
                }
                return lhs.id < rhs.id
            }
            let rowGap = gap(above: rank)
            var nominalY = origin.y + Double(rank) * LayoutMetrics.nodeSize.height
                + (rank > 0 ? (1...rank).reduce(0) { $0 + gap(above: $1) } : 0)
            if let above = rowMaxY[rank - 1] { nominalY = max(nominalY, above + rowGap) }
            var cursorX = origin.x
            var rowFrames: [(id: String, frame: BoardRect)] = []
            for object in row {
                if let limit = wrapLooseAt, !linked.contains(object.id), cursorX > origin.x,
                   let bottom = rowMaxY[rank] {
                    let width = (sizes[object.id]?.width ?? LayoutMetrics.nodeSize.width)
                        + (reserve[object.id]?.width ?? 0)
                    if cursorX + width > origin.x + limit {
                        nominalY = bottom + LayoutMetrics.looseLineGap
                        cursorX = origin.x
                    }
                }
                // Keyed on the edge, not the rank: every node in a cycle can share a rank.
                let belowParents = (parents[object.id] ?? []).compactMap { parent -> Double? in
                    guard let maxY = (footprints[parent] ?? frames[parent])?.maxY else { return nil }
                    return maxY + max(rowGap, LayoutMetrics.rowGap(
                        forEdgeLabel: labels[EdgeEnds(from: parent, to: object.id)]?.tallest))
                }.max()
                let y = max(nominalY, belowParents ?? nominalY)
                var startX = Self.meanParentX(of: object.id, parents: parents, frames: frames) ?? cursorX
                // `frame.height` may be a size hint from `DrawPlanner`; `nodeSize` is the floor under it.
                let size = sizes[object.id] ?? BoardSize(
                    width: LayoutMetrics.nodeSize.width,
                    height: max(object.frame.height, LayoutMetrics.nodeSize.height)
                )
                for sibling in rowFrames {
                    for parent in parents[object.id] ?? [] {
                        guard let mine = labels[EdgeEnds(from: parent, to: object.id)]?.widest,
                              let theirs = labels[EdgeEnds(from: parent, to: sibling.id)]?.widest else { continue }
                        let centre = sibling.frame.midX + LayoutMetrics.siblingSpacing(theirs, mine)
                        startX = max(startX, centre - size.width / 2)
                    }
                }
                // The node and its notes' room move as one block.
                let room = reserve[object.id]
                var block = footprint(BoardRect(origin: BoardPoint(x: max(startX, cursorX), y: y), size: size),
                                      reserve: room)
                block = Self.slideRight(block, avoiding: occupied)
                let frame = BoardRect(origin: block.origin, size: size)
                occupied.append(block)
                frames[object.id] = frame
                footprints[object.id] = block
                out[object.id] = frame
                rowFrames.append((object.id, frame))
                cursorX = block.maxX + LayoutMetrics.hGap
                rowMaxY[rank] = max(rowMaxY[rank] ?? block.maxY, block.maxY)
            }
        }
        return out
    }

    // MARK: - Helpers

    static func footprint(_ frame: BoardRect, reserve: BoardSize?) -> BoardRect {
        guard let reserve else { return frame }
        return BoardRect(x: frame.minX, y: frame.minY,
                      width: frame.width + LayoutMetrics.noteSideGap + reserve.width,
                      height: max(frame.height, reserve.height))
    }

    /// Without back edges, so a cycle is laid out downward from where it is entered.
    static func ranks(ids: Set<String>, edges allEdges: [CanvasObject.EdgePayload]) -> [String: Int] {
        ranks(ids: ids, forwardEdges: forwardEdges(ids: ids, edges: allEdges))
    }

    static func ranks(ids: Set<String>, forwardEdges edges: [CanvasObject.EdgePayload]) -> [String: Int] {
        var children: [String: [String]] = [:]
        var indegree: [String: Int] = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
        for edge in edges where ids.contains(edge.from) && ids.contains(edge.to) && edge.from != edge.to {
            children[edge.from, default: []].append(edge.to)
            indegree[edge.to, default: 0] += 1
        }
        var rank: [String: Int] = [:]
        var queue = ids.filter { indegree[$0] == 0 }.sorted()
        for id in queue { rank[id] = 0 }
        var seen = Set(queue)
        while !queue.isEmpty {
            let id = queue.removeFirst()
            for child in (children[id] ?? []).sorted() {
                rank[child] = max(rank[child] ?? 0, (rank[id] ?? 0) + 1)
                indegree[child]! -= 1
                if indegree[child] == 0, !seen.contains(child) { seen.insert(child); queue.append(child) }
            }
        }
        for id in ids where rank[id] == nil { rank[id] = 0 } // Unreachable once back edges are gone; kept as a guard.
        return rank
    }

    /// Depth-first from the nodes nothing points into, in id order. An edge to a node on the stack
    /// is a back edge.
    static func backEdges(ids: Set<String>, edges: [CanvasObject.EdgePayload]) -> Set<Int> {
        var out: [String: [Int]] = [:]
        var indegree: [String: Int] = Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) })
        for (index, edge) in edges.enumerated()
        where ids.contains(edge.from) && ids.contains(edge.to) && edge.from != edge.to {
            out[edge.from, default: []].append(index)
            indegree[edge.to, default: 0] += 1
        }
        enum Mark { case onStack, done }
        var marks: [String: Mark] = [:]
        var back = Set<Int>()
        let starts = ids.filter { indegree[$0] == 0 }.sorted() + ids.sorted()
        for start in starts where marks[start] == nil {
            // Iterative, so a long chain cannot overflow the stack.
            var stack: [(id: String, next: Int)] = [(start, 0)]
            marks[start] = .onStack
            while let top = stack.last {
                let edgesOut = out[top.id] ?? []
                guard top.next < edgesOut.count else {
                    marks[top.id] = .done
                    stack.removeLast()
                    continue
                }
                stack[stack.count - 1].next += 1
                let index = edgesOut[top.next]
                let child = edges[index].to
                switch marks[child] {
                case .onStack: back.insert(index)
                case .done: break
                case nil:
                    marks[child] = .onStack
                    stack.append((child, 0))
                }
            }
        }
        return back
    }

    static func forwardEdges(ids: Set<String>, edges: [CanvasObject.EdgePayload]) -> [CanvasObject.EdgePayload] {
        let back = backEdges(ids: ids, edges: edges)
        return edges.enumerated().filter { !back.contains($0.offset) }.map(\.element)
    }

    private struct EdgeEnds: Hashable {
        var from: String
        var to: String
    }

    static func parents(edges: [CanvasObject.EdgePayload]) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for edge in edges where edge.from != edge.to { out[edge.to, default: []].append(edge.from) }
        return out
    }

    static func meanParentX(of id: String, parents: [String: [String]], frames: [String: BoardRect]) -> Double? {
        let xs = (parents[id] ?? []).compactMap { frames[$0]?.minX }
        guard !xs.isEmpty else { return nil }
        return xs.reduce(0, +) / Double(xs.count)
    }

    static func slideRight(_ frame: BoardRect, avoiding occupied: [BoardRect], gap: Double = 1) -> BoardRect {
        var candidate = frame
        var guardCount = 0
        while occupied.contains(where: { $0.insetBy(dx: -gap, dy: -gap).intersects(candidate) }), guardCount < 10_000 {
            candidate.origin.x += LayoutMetrics.hGap
            guardCount += 1
        }
        return candidate
    }

    static func slideDown(_ frame: BoardRect, avoiding occupied: [BoardRect]) -> BoardRect {
        var candidate = frame
        var guardCount = 0
        while occupied.contains(where: { $0.insetBy(dx: -1, dy: -1).intersects(candidate) }), guardCount < 10_000 {
            candidate.origin.y += LayoutMetrics.vGap
            guardCount += 1
        }
        return candidate
    }
}
