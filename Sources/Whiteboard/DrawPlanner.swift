import Base
import Foundation

/// Writes to apply atomically, plus what could not be planned and why (reported to the model).
public struct DrawPlan: Equatable, Sendable {
    public let writes: [CanvasWrite]
    public let skipped: [String]
    public let created: Int
    public let updated: Int
    public let connected: Int
    /// Cascades included.
    public let deleted: Int
    /// Chooses "Cleared" over "Deleted" in `sentence(for:)`.
    public let clearedBoard: Bool

    public init(
        writes: [CanvasWrite], skipped: [String], created: Int, updated: Int, connected: Int,
        deleted: Int = 0, clearedBoard: Bool = false
    ) {
        self.writes = writes; self.skipped = skipped; self.created = created
        self.updated = updated; self.connected = connected
        self.deleted = deleted; self.clearedBoard = clearedBoard
    }
}

/// Pure: no coordinator and no actor.
public enum DrawPlanner {
    public static func edgeID(from: String, to: String) -> String { "edge:\(from)->\(to)" }

    public static let decisionShape = "diamond"
    /// A node other elements are moved into (a queue, a visited set). Renders as a rectangle.
    public static let containerShape = "container"
    /// A chip that stands for a node in a container's slot; the node never leaves its structure. Renders as an ellipse.
    public static let tokenShape = "token"
    /// A state walk's example item: a small circle. Renders as an ellipse.
    public static let itemShape = "item"
    /// Rows render left-aligned in monospace, never wrapped.
    public static let codeBlockShape = "code-block"
    public static let codeLineShape = "code-line"
    static let codeRowHeight: Double = 36
    /// The island draws code at 0.6 × 20 px per character.
    static let codeCharWidth: Double = 12

    /// Right of the example or below it, whichever fits a 1440 × 900 view at the larger scale.
    static func codePlacement(exampleBounds: BoardRect, codeSize: BoardSize,
                              viewport: BoardSize = BoardSize(width: 1440, height: 900)) -> (right: Bool, scale: Double) {
        func scale(_ size: BoardSize) -> Double {
            min(1, Double(min(viewport.width / max(size.width, 1), viewport.height / max(size.height, 1))))
        }
        let right = BoardSize(width: exampleBounds.width + codeGap + codeSize.width,
                           height: max(exampleBounds.height, codeSize.height))
        let below = BoardSize(width: max(exampleBounds.width, codeSize.width),
                           height: exampleBounds.height + codeGap + codeSize.height)
        let (r, b) = (scale(right), scale(below))
        return r >= b ? (true, r) : (false, b)
    }
    static let codePadding: Double = 16
    static let codeBand: Double = 36
    static let codeGap: Double = 80

    /// 1-based number, two spaces, the line with leading spaces kept.
    public static func codeRowLabel(_ number: Int, _ line: String) -> String {
        "\(number)  " + line
    }

    public static func itemSize(_ label: String?) -> BoardSize {
        let text = label ?? ""
        for side in stride(from: 64.0, through: 640.0, by: 8.0) {
            let budget = ElementMapping.itemTextWidth(in: side)
            let lines = ElementMapping.wrapCompactLabel(text, maxWidth: budget)
            if Double(lines.count) * ElementMapping.labelHeight <= budget,
               lines.allSatisfy({ ElementMapping.labelWidth($0) <= budget }) {
                return BoardSize(width: side, height: side)
            }
        }
        return BoardSize(width: 640, height: 640)
    }

    public static func tokenSize(_ label: String?) -> BoardSize {
        let count = Double((label ?? "").count)
        return BoardSize(width: max(56, min(150, count * 11 + 30)), height: 40)
    }
    /// Not a walk state: a walk restyle changes colours and leaves the marker alone.
    public static let unverifiedMarker = "unverified"
    /// `CanvasObject.Style.motion` for an element a walk moved with `travel`.
    public static let travelMotion = "travel"
    /// The clear space a settled note keeps from every other shape.
    static let noteGap: Double = 16
    /// Roughness 0.
    public static let cleanLook = "clean"
    /// Roughness 2.
    public static let sketchLook = "sketch"

    /// Grows a coordinate geometry from its top-left to hold its label: wider when one line fits,
    /// else taller. A dot's label sits beside it; a wireframe sketch keeps its size.
    static func fittedToLabel(_ object: CanvasObject) -> CanvasObject {
        guard var geometry = object.style.geometry, !geometry.dot, object.style.marker != sketchLook,
              let label = object.label, !label.isEmpty else { return object }
        let inset = ElementMapping.labelInset, padding = ElementMapping.boundTextPadding
        var width = object.frame.width, height = object.frame.height
        let oneLine = ElementMapping.labelWidth(label)
        if !label.contains("\n"), oneLine <= ElementMapping.labelMaxLineWidth, oneLine > width - 2 * inset {
            width = (oneLine + 2 * inset).rounded(.up)
        }
        let lines = ElementMapping.wrapLabel(label, maxWidth: max(min(width - 2 * inset, ElementMapping.labelMaxLineWidth), 1))
        height = max(height, Double(lines.count) * ElementMapping.labelHeight + 2 * padding)
        guard width != object.frame.width || height != object.frame.height else { return object }
        geometry.width = width
        geometry.height = height
        var grown = object
        grown.style.geometry = geometry
        grown.frame.size = BoardSize(width: width, height: height)
        return grown
    }

    /// Grows from its top-left and pushes what it now covers; the person's drawings keep their
    /// size.
    private static func grownToFit(_ object: CanvasObject, in known: [String: CanvasObject]) -> CanvasObject {
        let item = object.kind == .node && object.style.shape == itemShape && !object.createdByPerson
        guard object.style.geometry == nil, object.frame != .zero,
              item || LayoutMetrics.isSizedToLabel(object, parent: object.parentID.flatMap { known[$0] }) else { return object }
        var grown = object
        let fit = item ? itemSize(object.label) : LayoutMetrics.fittedSize(for: object)
        grown.frame.size = BoardSize(width: max(object.frame.width, fit.width), height: max(object.frame.height, fit.height))
        return grown
    }

    public static func plan(_ ops: [DrawOperation], in document: CanvasDocument, layout: any LayoutEngine) -> DrawPlan {
        var skipped: [String] = []
        var created = 0, updated = 0, connected = 0, deleted = 0
        var clearedBoard = false
        var known: [String: CanvasObject] = document.objects
        var newObjects: [CanvasObject] = []
        var updates: [CanvasWrite] = []
        var updateIndex: [String: Int] = [:] // id -> index into `updates`
        var edges: [CanvasObject] = []
        var deletes: [CanvasWrite] = []
        // Moves are checked in op order but placed after layout, when every frame they read is real.
        var moves: [(id: String, op: DrawOperation, create: Bool)] = []
        // Lets a cycle be caught across moves in one batch.
        var plannedParent: [String: String?] = [:]
        // The label band may have grown.
        var relabeled: Set<String> = []
        var grewFrom: [String: BoardRect] = [:]
        func relabel(_ existing: CanvasObject, to next: CanvasObject) -> CanvasObject {
            let grown = grownToFit(fittedToLabel(next), in: known)
            if grown.frame.size != existing.frame.size, grewFrom[existing.id] == nil {
                grewFrom[existing.id] = existing.frame
                if let parent = grown.parentID, WalkLayout.isContainer(known[parent]) { relabeled.insert(parent) }
            }
            return grown
        }
        func parent(of id: String) -> String? {
            if let planned = plannedParent[id] { return planned }
            return known[id]?.parentID
        }

        // Merges into the queued write, since two updates to one id would share a baseRevision and
        // fail the batch. Returns `true` the first time an id is queued.
        @discardableResult
        func queueUpdate(_ object: CanvasObject, baseRevision: Int) -> Bool {
            let write = CanvasWrite(op: .update(object), baseRevision: baseRevision, author: .model)
            if let index = updateIndex[object.id] {
                updates[index] = write
                return false
            }
            updateIndex[object.id] = updates.count
            updates.append(write)
            return true
        }

        // Each id visited once, so a looping parent chain ends.
        func descendants(of id: String) -> [CanvasObject] {
            var out: [CanvasObject] = []
            var frontier = [id]
            var seen: Set<String> = [id]
            while let next = frontier.popLast() {
                let children = known.values
                    .filter { $0.parentID == next && $0.id != next }
                    .sorted { $0.id < $1.id }
                for child in children where seen.insert(child.id).inserted {
                    out.append(child)
                    frontier.append(child.id)
                }
            }
            return out
        }

        // `id` itself stays visible: it is the node the person is looking at.
        func setHidden(_ value: Bool, under id: String) {
            for object in descendants(of: id) where object.hidden != value {
                var next = object
                next.hidden = value
                queueUpdate(next, baseRevision: object.revision)
                known[object.id] = next
            }
        }

        func remove(_ object: CanvasObject) {
            deletes.append(CanvasWrite(op: .delete(id: object.id), baseRevision: object.revision, author: .model))
            known.removeValue(forKey: object.id)
            deleted += 1
        }

        // Placed after layout beside the drawing they explain; never laid out by the flow layout.
        var codeBlocks: [(id: String, lines: [String], nextTo: String?)] = []
        var codeFresh: Set<String> = []
        var tableBlocks: [(id: String, title: String, table: CanvasTable, nextTo: String?)] = []
        var tableFresh: Set<String> = []

        for op in ops {
            switch op.op {
            case DrawOperation.code:
                guard let id = op.id, !id.isEmpty else { skipped.append("create_code: missing id"); continue }
                let lines = (op.text ?? "").components(separatedBy: "\n")
                guard !lines.allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) else {
                    skipped.append("create_code \(id): no lines"); continue
                }
                codeBlocks.append((id, lines, op.nextTo))
                var frame = known[id] ?? CanvasObject(id: id, kind: .node, frame: .zero, label: op.label,
                                                       author: .model)
                frame.label = op.label ?? frame.label
                frame.style.shape = codeBlockShape
                if known[id] == nil { codeFresh.insert(id); created += 1 }
                known[id] = frame
                for (index, line) in lines.enumerated() {
                    let rowID = "\(id)_\(index + 1)"
                    var row = known[rowID] ?? CanvasObject(id: rowID, kind: .node, frame: .zero, label: nil,
                                                            author: .model, parentID: id)
                    row.label = codeRowLabel(index + 1, line)
                    row.style.shape = codeLineShape
                    row.parentID = id
                    if known[rowID] == nil { codeFresh.insert(rowID); created += 1 }
                    known[rowID] = row
                }
            case DrawOperation.table:
                guard let id = op.id, !id.isEmpty, let table = op.table,
                      !table.columns.isEmpty, !table.rowLines.isEmpty else {
                    skipped.append("create_table: missing table or columns"); continue
                }
                tableBlocks.append((id, op.label ?? "", table, op.nextTo))
                for object in tableObjects(id: id, title: op.label ?? "", table: table, origin: .zero, known: known) {
                    if known[object.id] == nil { tableFresh.insert(object.id); created += 1 }
                    known[object.id] = object
                }
            case DrawOperation.geometry:
                guard let id = op.id, let geometry = op.geometry,
                      geometry.width.isFinite, geometry.height.isFinite,
                      geometry.width > 0, geometry.height > 0 else {
                    skipped.append("create_geometry: invalid dimensions"); continue
                }
                var object = CanvasObject(id: id, kind: .node,
                                          frame: BoardRect(x: 0, y: 0, width: geometry.width, height: geometry.height),
                                          label: op.label, author: .model)
                object.style.geometry = geometry
                object.style.shape = "coordinate-geometry"
                object.style.marker = op.look == sketchLook ? sketchLook : cleanLook
                object = fittedToLabel(object)
                if let existing = known[id] {
                    object.frame.origin = existing.frame.origin
                    queueUpdate(object, baseRevision: existing.revision)
                    updated += 1
                } else {
                    newObjects.append(object)
                    created += 1
                }
                known[id] = object
            case DrawOperation.createNode:
                guard let id = op.id, !id.isEmpty else { skipped.append("create_node: missing id"); continue }
                let kind: CanvasObject.Kind = op.kind == "note" ? .note : .node
                if let existing = known[id] {
                    var next = existing
                    next.label = op.label ?? existing.label
                    next = relabel(existing, to: next)
                    if queueUpdate(next, baseRevision: existing.revision) { updated += 1 }
                    known[id] = next
                    if WalkLayout.isContainer(next) { relabeled.insert(id) }
                } else {
                    // Placed by `WalkLayout` in the next slot; the layered layout would order the row by id.
                    let walkParent = kind == .node && WalkLayout.isContainer(op.parent.flatMap { known[$0] })
                    var object = CanvasObject(id: id, kind: kind, frame: .zero, label: op.label, author: .model,
                                              parentID: walkParent ? nil : op.parent)
                    if walkParent, let box = op.parent {
                        moves.append((id, DrawOperation(op: DrawOperation.move, id: id, into: box), true))
                        plannedParent[id] = box
                    }
                    if kind == .node, op.kind == "decision" { object.style.shape = decisionShape }
                    if kind == .node, op.kind == "container" { object.style.shape = containerShape }
                    if kind == .node, op.kind == "token" { object.style.shape = tokenShape }
                    if kind == .node, op.kind == "item" { object.style.shape = itemShape }
                    // A size hint computed before layout, so a label past two lines grows the node instead of overflowing.
                    if kind == .node, let label = op.label {
                        let lines = ElementMapping.wrapLabel(label)
                        let wrappedHeight = Double(lines.count) * Double(ElementMapping.labelHeight)
                        object.frame = BoardRect(x: 0, y: 0, width: 0, height: max(LayoutMetrics.nodeSize.height, wrappedHeight))
                    }
                    newObjects.append(object); known[id] = object; created += 1
                }
            case DrawOperation.connect:
                guard let from = op.from, let to = op.to, !from.isEmpty, !to.isEmpty else {
                    skipped.append("connect: missing endpoint"); continue
                }
                if known[from] == nil { skipped.append("connect \(from) -> \(to): unknown \"\(from)\""); continue }
                if known[to] == nil { skipped.append("connect \(from) -> \(to): unknown \"\(to)\""); continue }
                let id = edgeID(from: from, to: to)
                if known[id] != nil { continue } // idempotent re-connect
                let edge = CanvasObject(id: id, kind: .edge, frame: .zero, author: .model,
                                        edge: .init(from: from, to: to, edgeLabel: op.label))
                edges.append(edge); known[id] = edge; connected += 1
            case DrawOperation.update:
                guard let id = op.id, let label = op.label, !id.isEmpty, !label.isEmpty else {
                    skipped.append("update: missing id or label"); continue
                }
                guard let existing = known[id], existing.kind != .edge, existing.kind != .island else {
                    skipped.append("update \(id): unknown \"\(id)\""); continue
                }
                var next = existing
                if let geometry = existing.style.geometry, existing.label?.isEmpty ?? true, geometry.captions.count == 1 {
                    // A geometry whose only words are one caption is relabelled in place, so the
                    // slot keeps its place and size.
                    var words = geometry
                    words.captions[0].text = label
                    let wide = max(words.width, Double(label.count) * 12 + words.captions[0].x)
                    words.width = wide
                    next.style.geometry = words
                    next.frame = BoardRect(x: existing.frame.minX, y: existing.frame.minY,
                                           width: wide, height: existing.frame.height)
                } else {
                    next.label = label
                    next = relabel(existing, to: next)
                }
                if queueUpdate(next, baseRevision: existing.revision) { updated += 1 }
                known[id] = next
                if WalkLayout.isContainer(next) { relabeled.insert(id) }
            case DrawOperation.move:
                guard let id = op.id, !id.isEmpty else { skipped.append("move: missing id"); continue }
                guard let object = known[id], object.kind != .edge, object.kind != .island else {
                    skipped.append("move \(id): unknown \"\(id)\""); continue
                }
                // Lock only what the person drew; Canvas's drawings stay movable after a nudge.
                guard !object.createdByPerson else { skipped.append("move \(id): created by the person"); continue }
                if let problem = moveProblem(op, of: object, in: known, parent: parent(of:)) {
                    skipped.append("move \(id): \(problem)"); continue
                }
                if op.travel == true, object.style.motion != travelMotion {
                    // The page shows this move, and later ones, as travel.
                    var travelling = object
                    travelling.style.motion = travelMotion
                    known[id] = travelling
                }
                moves.append((id, op, false))
                if let into = op.into ?? op.before.flatMap({ parent(of: $0) }) {
                    plannedParent[id] = .some(into)
                } else if WalkLayout.isContainer(parent(of: id).flatMap { known[$0] }) {
                    plannedParent[id] = .some(nil)
                }
            case DrawOperation.restyle where op.style == unverifiedMarker:
                // A node with no source carries a marker instead of a separate "unverified" note.
                guard let id = op.id, let existing = known[id], existing.kind == .node else {
                    skipped.append("restyle \(op.id ?? ""): unknown \"\(op.id ?? "")\""); continue
                }
                var next = existing
                next.style.marker = unverifiedMarker
                known[id] = next
                if !newObjects.contains(where: { $0.id == id }) {
                    queueUpdate(next, baseRevision: existing.revision)
                }
            case DrawOperation.restyle:
                guard let id = op.id, !id.isEmpty else { skipped.append("restyle: missing id"); continue }
                guard let name = op.style, let walk = WalkStyle(rawValue: name) else {
                    skipped.append("restyle \(id): unknown style \"\(op.style ?? "")\""); continue
                }
                guard let existing = known[id], existing.kind != .island else {
                    skipped.append("restyle \(id): unknown \"\(id)\""); continue
                }
                var next = existing
                next.style.stroke = walk.stroke
                next.style.fill = walk.fill
                known[id] = next
                if let index = edges.firstIndex(where: { $0.id == id }) {
                    edges[index].style = next.style
                } else if !newObjects.contains(where: { $0.id == id }), !codeFresh.contains(id), !tableFresh.contains(id) {
                    queueUpdate(next, baseRevision: existing.revision)
                }
            case DrawOperation.paint:
                guard let id = op.id, let existing = known[id], existing.kind != .island else {
                    skipped.append("paint \(op.id ?? ""): unknown \"\(op.id ?? "")\""); continue
                }
                var next = existing
                if let stroke = op.stroke { next.style.stroke = stroke }
                if let fill = op.fill { next.style.fill = fill }
                if let text = op.textColor { next.style.text = text }
                if let look = op.look { next.style.marker = look }
                known[id] = next
                if let index = edges.firstIndex(where: { $0.id == id }) {
                    edges[index].style = next.style
                } else if !newObjects.contains(where: { $0.id == id }), !codeFresh.contains(id), !tableFresh.contains(id) {
                    queueUpdate(next, baseRevision: existing.revision)
                }
            case DrawOperation.fade:
                guard let id = op.id, let existing = known[id], existing.kind != .island else {
                    skipped.append("fade \(op.id ?? ""): unknown \"\(op.id ?? "")\""); continue
                }
                guard let opacity = op.opacity, opacity.isFinite else {
                    skipped.append("fade \(id): missing opacity"); continue
                }
                var next = existing
                let percent = Int((max(0, min(1, opacity)) * 100).rounded())
                next.style.opacity = percent == 100 ? nil : percent
                known[id] = next
                if let index = edges.firstIndex(where: { $0.id == id }) {
                    edges[index].style = next.style
                } else if let index = newObjects.firstIndex(where: { $0.id == id }) {
                    newObjects[index].style = next.style
                } else if !codeFresh.contains(id), !tableFresh.contains(id) {
                    queueUpdate(next, baseRevision: existing.revision)
                }
            case DrawOperation.annotate:
                guard let target = op.id, let text = op.text, !text.isEmpty else { skipped.append("annotate: missing id or text"); continue }
                guard known[target] != nil else { skipped.append("annotate \(target): unknown \"\(target)\""); continue }
                let digest = text.unicodeScalars.reduce(5381) { (33 &* $0) &+ Int($1.value) }
                let id = "note:\(target):\(String(UInt(bitPattern: digest), radix: 36))"
                if known[id] != nil { continue }
                let note = CanvasObject(id: id, kind: .note, frame: .zero, label: text, author: .model, parentID: target)
                newObjects.append(note); known[id] = note; created += 1
            case DrawOperation.delete:
                guard let id = op.id, !id.isEmpty else { skipped.append("delete: missing id"); continue }
                guard let target = known[id] else { skipped.append("delete \(id): unknown \"\(id)\""); continue }
                // A deleted node takes its edges and notes with it, so no dangling reference survives.
                if target.kind == .node {
                    // Snapshot first: `remove` mutates `known` inside this loop.
                    let danglingEdges = known.values.filter { $0.kind == .edge && ($0.edge?.from == id || $0.edge?.to == id) }
                    for edge in danglingEdges { remove(edge) }
                    let danglingNotes = known.values.filter { $0.kind == .note && $0.parentID == id }
                    for note in danglingNotes { remove(note) }
                }
                // A table is one compound drawing; its parts go with the frame.
                if target.style.shape == tableFrameShape {
                    for child in descendants(of: id) { remove(child) }
                }
                remove(target)
            case DrawOperation.clear:
                // Islands and the user's hand-drawn scenes are never cleared.
                let everything = known.values.filter { $0.kind != .island }
                for object in everything { remove(object) }
                clearedBoard = true
            case DrawOperation.collapse, DrawOperation.expand:
                // `CanvasDrawer` turns a first expand into `create_node` ops; an expand reaching here re-shows hidden children.
                guard let id = op.id, !id.isEmpty else { skipped.append("\(op.op): missing id"); continue }
                guard known[id] != nil else { skipped.append("\(op.op) \(id): unknown \"\(id)\""); continue }
                setHidden(op.op == DrawOperation.collapse, under: id)
            default:
                skipped.append("\(op.op): unknown operation")
            }
        }

        // An edge can arrive after its endpoints. Reflow the connected component while every node
        // in it is model-owned.
        let freshIDs = Set(newObjects.map(\.id))
        // Laid out by `WalkLayout` only: a reflow would put the row back in id order.
        let walkIDs = Set(known.values.compactMap { object -> String? in
            WalkLayout.isContainer(object) || WalkLayout.isContainer(object.parentID.flatMap { known[$0] })
                ? object.id : nil
        })
        let allEdges = known.values.compactMap { $0.kind == .edge ? $0.edge : nil }
        let modelNodeIDs = Set(known.values.compactMap { object -> String? in
            object.kind == .node && object.author == .model && !walkIDs.contains(object.id) ? object.id : nil
        })
        let newModelEdges = edges.compactMap(\.edge).filter {
            modelNodeIDs.contains($0.from) && modelNodeIDs.contains($0.to)
        }
        var reflowNodeIDs = Set(newModelEdges.flatMap { [$0.from, $0.to] })
        var frontier = Array(reflowNodeIDs)
        while let nodeID = frontier.popLast() {
            for edge in allEdges where modelNodeIDs.contains(edge.from) && modelNodeIDs.contains(edge.to) {
                let neighbour: String?
                if edge.from == nodeID { neighbour = edge.to }
                else if edge.to == nodeID { neighbour = edge.from }
                else { neighbour = nil }
                if let neighbour, reflowNodeIDs.insert(neighbour).inserted { frontier.append(neighbour) }
            }
        }

        let reflowNoteIDs = Set(known.values.compactMap { object -> String? in
            object.kind == .note && object.author == .model
                && object.parentID.map(reflowNodeIDs.contains) == true
                ? object.id : nil
        })
        let reflowIDs = reflowNodeIDs.union(reflowNoteIDs)
        let existingReflowObjects = known.values.filter {
            reflowIDs.contains($0.id) && !freshIDs.contains($0.id)
        }
        let layoutIDs = freshIDs.union(reflowIDs)
        let layoutObjects = newObjects + existingReflowObjects
        // A fresh node's frame may be only a height hint. Reflowed objects are unplaced; the rest are obstacles.
        let placed = known.values.filter {
            !layoutIDs.contains($0.id) && $0.frame != .zero
                && $0.kind != .island && $0.kind != .edge
        }
        let frames = layout.place(unplaced: layoutObjects, placed: placed, edges: allEdges)
            .filter { freshIDs.contains($0.key) || !walkIDs.contains($0.key) }

        // Deletes first, so "clear and draw" in one batch clears before it draws.
        var writes: [CanvasWrite] = deletes
        for var object in newObjects {
            object.frame = frames[object.id] ?? BoardRect(origin: LayoutMetrics.origin, size: LayoutMetrics.nodeSize)
            if let geometry = object.style.geometry {
                object.frame.size = BoardSize(width: geometry.width, height: geometry.height)
            }
            if object.style.shape == tokenShape { object.frame.size = tokenSize(object.label) }
            if object.style.shape == itemShape {
                let size = itemSize(object.label)
                object.frame = BoardRect(x: object.frame.midX - size.width / 2, y: object.frame.midY - size.height / 2,
                                      width: size.width, height: size.height)
            }
            known[object.id]?.frame = object.frame
        }

        // A placed container that grew to hold new children must be written in this batch, or children spill out.
        for id in frames.keys.sorted() where !freshIDs.contains(id) {
            guard let frame = frames[id], var object = known[id], object.frame != frame else { continue }
            object.frame = frame
            known[id] = object
            // Growing is not renaming, so `updated` does not move.
            queueUpdate(object, baseRevision: object.revision)
        }

        // A fresh object takes its move in its create; an existing one gets a merged update, keeping one atomic push.
        func commit(_ object: CanvasObject) {
            known[object.id] = object
            guard !freshIDs.contains(object.id) else { return }
            queueUpdate(object, baseRevision: object.revision)
        }
        var beforeWalk = known
        for (id, frame) in grewFrom { beforeWalk[id]?.frame = frame }
        for (id, op, create) in moves {
            let name = create ? "create_node \(id)" : "move \(id)"
            guard let object = known[id] else { skipped.append("\(name): deleted in the same batch"); continue }
            if let into = op.into, known[into] == nil {
                skipped.append("\(name): container \"\(into)\" was deleted"); continue
            }
            for changed in WalkLayout.moved(object, by: op, in: known) { commit(changed) }
        }
        for id in relabeled.sorted() where known[id] != nil {
            for changed in WalkLayout.repacked(id, in: known) { commit(changed) }
        }
        for changed in WalkLayout.makingRoom(before: beforeWalk, after: known, grown: Set(grewFrom.keys)) {
            commit(changed)
        }
        // Walk packing and `next_to` place notes without looking, so a note can cover a shape.
        for settled in WalkLayout.settledNotes(in: known, before: document.objects) {
            commit(settled)
        }

        var codeWrites: [CanvasWrite] = []
        for block in codeBlocks {
            let rows = block.lines.indices.map { "\(block.id)_\($0 + 1)" }
            let mine = Set([block.id] + rows)
            let anchor = codeAnchor(block.nextTo, in: known, excluding: mine)
            let widest = block.lines.map(\.count).max() ?? 0
            let gutter: Double = rows.count >= 10 ? 4 : 3
            let width = max(Double(widest) * codeCharWidth + 2 * codePadding + gutter * codeCharWidth, 240)
            let height = codeBand + Double(rows.count) * codeRowHeight + codePadding
            var origin = BoardPoint(x: (anchor?.maxX ?? LayoutMetrics.origin.x) + (anchor == nil ? 0 : codeGap),
                                 y: anchor?.minY ?? LayoutMetrics.origin.y)
            // Never on top of anything else on the board.
            if let existing = document[block.id], existing.style.shape == codeBlockShape {
                origin = existing.frame.origin
            } else if let anchor {
                let example = anchor
                let size = BoardSize(width: width, height: height)
                let placement = Self.codePlacement(exampleBounds: example, codeSize: size)
                let obstacles = codeObstacles(in: known, excluding: mine)
                let spot = Self.codeSpot(exampleBounds: example, codeSize: size, preferRight: placement.right,
                                         avoiding: obstacles)
                origin = spot.frame.origin
                Trace.line("code placement=\(spot.right ? "right" : "below") scale="
                           + String(format: "%.2f", placement.scale) + " code=\(Int(width))x\(Int(height))"
                           + " preferred=\(placement.right ? "right" : "below") how=\(spot.how)")
            }
            var placedIDs = [block.id]
            known[block.id]?.frame = BoardRect(origin: origin, size: BoardSize(width: width, height: height))
            for (index, rowID) in rows.enumerated() {
                known[rowID]?.frame = BoardRect(x: origin.x + codePadding / 2,
                                             y: origin.y + codeBand + Double(index) * codeRowHeight,
                                             width: width - codePadding, height: codeRowHeight)
                placedIDs.append(rowID)
            }
            var extra = rows.count + 1
            while let stale = known["\(block.id)_\(extra)"], stale.parentID == block.id {
                remove(stale)
                writes.append(deletes.removeLast())
                extra += 1
            }
            for id in placedIDs {
                guard let object = known[id] else { continue }
                if codeFresh.contains(id) {
                    codeWrites.append(CanvasWrite(op: .create(object), baseRevision: nil, author: .model))
                } else {
                    queueUpdate(object, baseRevision: object.revision)
                }
            }
            Trace.line("code block drawn lines=\(rows.count) beside=\(block.nextTo ?? "none")"
                       + " anchor=\(anchor.map { "\(Int($0.maxX)),\(Int($0.minY))" } ?? "none") id=\(block.id)")
        }

        // Repeated snapshots keep the first origin.
        for block in tableBlocks {
            let mine = Set(block.table.objectIDs(block.id))
            let anchor = codeAnchor(block.nextTo, in: known, excluding: mine)
            let size = known[block.id]?.frame.size ?? .zero
            var origin = BoardPoint(x: LayoutMetrics.origin.x, y: LayoutMetrics.origin.y)
            if let existing = document[block.id], existing.style.shape == tableFrameShape {
                origin = existing.frame.origin
            } else if let anchor {
                let placement = codePlacement(exampleBounds: anchor, codeSize: size)
                origin = codeSpot(exampleBounds: anchor, codeSize: size, preferRight: placement.right,
                                  avoiding: codeObstacles(in: known, excluding: mine)).frame.origin
            }
            for object in tableObjects(id: block.id, title: block.title, table: block.table, origin: origin, known: known) {
                known[object.id] = object
                if tableFresh.contains(object.id) {
                    codeWrites.append(CanvasWrite(op: .create(object), baseRevision: nil, author: .model))
                } else {
                    queueUpdate(object, baseRevision: object.revision)
                }
            }
            Trace.line("table drawn columns=\(block.table.columns.count) rows=\(block.table.rows.count) id=\(block.id)")
        }

        for object in newObjects {
            writes.append(CanvasWrite(op: .create(known[object.id] ?? object), baseRevision: nil, author: .model))
        }
        writes.append(contentsOf: codeWrites)
        // A queued update still has the old frame and would overwrite the fresh placement.
        writes.append(contentsOf: updates.filter { !freshIDs.contains($0.id) && !codeFresh.contains($0.id) })
        writes.append(contentsOf: edges.map { CanvasWrite(op: .create($0), baseRevision: nil, author: .model) })
        return DrawPlan(
            writes: writes, skipped: skipped, created: created, updated: updated, connected: connected,
            deleted: deleted, clearedBoard: clearedBoard
        )
    }

    /// Islands, edges and hidden elements are not obstacles.
    static func codeObstacles(in known: [String: CanvasObject], excluding: Set<String>) -> [BoardRect] {
        known.values.filter {
            !excluding.contains($0.id) && !($0.parentID.map(excluding.contains) ?? false)
                && $0.kind != .island && $0.kind != .edge && $0.frame != .zero && !$0.hidden
        }.map(\.frame)
    }

    /// The preferred side, else the other, else the preferred spot moved on until clear. `how` is for the trace.
    static func codeSpot(exampleBounds example: BoardRect, codeSize: BoardSize, preferRight: Bool,
                         avoiding obstacles: [BoardRect]) -> (frame: BoardRect, right: Bool, how: String) {
        let right = BoardRect(origin: BoardPoint(x: example.maxX + codeGap, y: example.minY), size: codeSize)
        let below = BoardRect(origin: BoardPoint(x: example.minX, y: example.maxY + codeGap), size: codeSize)
        func clear(_ frame: BoardRect) -> Bool {
            !obstacles.contains { $0.insetBy(dx: -1, dy: -1).intersects(frame) }
        }
        let (first, second) = preferRight ? (right, below) : (below, right)
        if clear(first) { return (first, preferRight, "preferred") }
        if clear(second) { return (second, !preferRight, "other_side") }
        let moved = preferRight
            ? LayeredLayout.slideRight(first, avoiding: obstacles)
            : LayeredLayout.slideDown(first, avoiding: obstacles)
        return (moved, preferRight, "moved_clear")
    }

    /// The bounds of `nextTo`'s outermost box and its `DrawingNamespace`; with no `nextTo`, everything Canvas drew.
    static func codeAnchor(_ nextTo: String?, in known: [String: CanvasObject], excluding: Set<String>) -> BoardRect? {
        let candidates = known.values.filter {
            !excluding.contains($0.id) && $0.kind != .island && $0.kind != .edge && $0.frame != .zero && !$0.hidden
        }
        func root(_ id: String) -> String {
            var current = id
            var seen: Set<String> = [id]
            while let parent = known[current]?.parentID, known[parent] != nil, seen.insert(parent).inserted {
                current = parent
            }
            return current
        }
        let namespace = DrawingNamespace.of
        var picked = candidates.filter { $0.author == .model }
        if let nextTo, known[nextTo] != nil {
            let top = root(nextTo)
            let space = namespace(nextTo)
            picked = candidates.filter { root($0.id) == top || (space != nil && namespace($0.id) == space) }
        }
        guard let first = picked.first else { return nil }
        return picked.dropFirst().reduce(first.frame) { $0.union($1.frame) }
    }

    /// Checked before anything is written, so a bad move is dropped alone and never creates an element.
    static func moveProblem(_ op: DrawOperation, of object: CanvasObject, in known: [String: CanvasObject],
                            parent: (String) -> String?) -> String? {
        if let into = op.into {
            guard let box = known[into] else { return "unknown container \"\(into)\"" }
            guard box.kind == .node, box.style.shape == containerShape else { return "\"\(into)\" is not a container" }
            var cursor: String? = into
            var seen: Set<String> = []
            while let id = cursor, seen.insert(id).inserted {
                if id == object.id { return "\"\(into)\" is inside \"\(object.id)\"" }
                cursor = parent(id)
            }
            return nil
        }
        if let member = op.before {
            guard member != object.id, let box = known[member]?.parentID.flatMap({ known[$0] }),
                  box.kind == .node, box.style.shape == containerShape else {
                return "\"\(member)\" is not in a container"
            }
            var cursor: String? = box.id
            var seen: Set<String> = []
            while let id = cursor, seen.insert(id).inserted {
                if id == object.id { return "\"\(box.id)\" is inside \"\(object.id)\"" }
                cursor = parent(id)
            }
            return nil
        }
        if let anchor = op.nextTo ?? op.below {
            guard let other = known[anchor], other.kind != .edge, other.kind != .island, anchor != object.id else {
                return "unknown element \"\(anchor)\""
            }
            return nil
        }
        if op.x != nil, op.y != nil { return nil }
        return "needs into, before, next_to, below, or x and y"
    }
}

/// Places a container's members in one row in arrival order and grows the container to hold them.
/// The only placer, so a hand drag of the box is undone by the next pack.
enum WalkLayout {
    static let slotGap = LayoutMetrics.containerPadding / 2

    /// A note on the container is not a member.
    static func members(of containerID: String, in known: [String: CanvasObject]) -> [CanvasObject] {
        known.values
            .filter { $0.parentID == containerID && $0.id != containerID && isMember($0) }
            .sorted { ($0.frame.minX, $0.frame.minY, $0.id) < ($1.frame.minX, $1.frame.minY, $1.id) }
    }

    static func isMember(_ object: CanvasObject) -> Bool {
        object.kind != .note && object.kind != .edge && object.kind != .island
    }

    static func isContainer(_ object: CanvasObject?) -> Bool {
        object?.kind == .node && object?.style.shape == DrawPlanner.containerShape
    }

    /// The element, containers it left or joined, a moved container's members, and attached notes.
    static func moved(_ object: CanvasObject, by op: DrawOperation, in known: [String: CanvasObject]) -> [CanvasObject] {
        var current = known
        var changed: [String: CanvasObject] = [:]
        func set(_ next: CanvasObject) {
            guard current[next.id] != next else { return }
            current[next.id] = next
            changed[next.id] = next
        }

        var next = object
        if next.frame.width == 0 { next.frame.size.width = LayoutMetrics.nodeSize.width }
        if next.frame.height == 0 { next.frame.size.height = LayoutMetrics.nodeSize.height }
        let left = isContainer(object.parentID.flatMap { current[$0] }) ? object.parentID : nil

        if let member = op.before, let box = current[member]?.parentID, isContainer(current[box]) {
            // The element takes the slot before `member`; later members move over one slot.
            next.parentID = box
            set(next)
            if let left, left != box { pack(left, appending: nil, in: current).forEach(set) }
            pack(box, appending: object.id, before: member, in: current).forEach(set)
        } else if let into = op.into {
            if left != into {
                next.parentID = into
                set(next)
                if let left { pack(left, appending: nil, in: current).forEach(set) }
                pack(into, appending: object.id, in: current).forEach(set)
            } else {
                // A member the person dragged inside its container goes back into its slot.
                set(next)
                pack(into, appending: nil, in: current).forEach(set)
            }
        } else {
            if let anchor = op.nextTo.flatMap({ current[$0] }), let dx = op.x, let dy = op.y {
                // `next_to` with `x` and `y` is an offset from the anchor's top-left.
                next.frame.origin = BoardPoint(x: anchor.frame.minX + Double(dx), y: anchor.frame.minY + Double(dy))
            } else if let anchor = op.nextTo.flatMap({ current[$0] }) {
                next.frame.origin = BoardPoint(x: anchor.frame.maxX + LayoutMetrics.hGap, y: anchor.frame.minY)
            } else if let anchor = op.below.flatMap({ current[$0] }) {
                next.frame.origin = BoardPoint(x: anchor.frame.minX, y: anchor.frame.maxY + LayoutMetrics.vGap / 2)
            } else if let x = op.x, let y = op.y {
                next.frame.origin = BoardPoint(x: x, y: y)
            }
            if left != nil { next.parentID = nil }
            set(next)
            if let left { pack(left, appending: nil, in: current).forEach(set) }
        }
        if isContainer(current[object.id]) { pack(object.id, appending: nil, in: current).forEach(set) }

        // A box that grew or moved inside another re-packs that box up to the top, so the row never overlaps itself.
        func shift(_ id: String, dx: Double, dy: Double, depth: Int = 0) {
            guard depth < 6, dx != 0 || dy != 0 else { return }
            let kids = current.values.filter { $0.parentID == id && $0.id != id && isMember($0) }
            for kid in kids {
                var next = kid
                next.frame = kid.frame.offsetBy(dx: dx, dy: dy)
                set(next)
                if isContainer(next) { shift(kid.id, dx: dx, dy: dy, depth: depth + 1) }
            }
        }
        func repack(_ id: String) {
            let before = Dictionary(members(of: id, in: current).map { ($0.id, $0.frame.origin) },
                                    uniquingKeysWith: { first, _ in first })
            for next in pack(id, appending: nil, in: current) {
                let old = before[next.id]
                set(next)
                if let old, isContainer(next), old != next.frame.origin {
                    shift(next.id, dx: next.frame.minX - old.x, dy: next.frame.minY - old.y)
                }
            }
        }
        for (id, box) in Array(changed) where id != object.id && isContainer(box) {
            guard let old = known[id], old.frame != .zero, old.frame.origin != box.frame.origin,
                  isContainer(box.parentID.flatMap { current[$0] }) else { continue }
            shift(id, dx: box.frame.minX - old.frame.minX, dy: box.frame.minY - old.frame.minY)
        }
        var parents = Set(changed.values.filter { isContainer($0) }.compactMap(\.parentID))
            .filter { isContainer(current[$0]) }
        var rounds = 0
        while !parents.isEmpty, rounds < 6 {
            rounds += 1
            var next: Set<String> = []
            for parent in parents.sorted() {
                repack(parent)
                if let up = current[parent]?.parentID, isContainer(current[up]) { next.insert(up) }
            }
            parents = next
        }
        notesFollow(changed: &changed, original: known, current: &current)
        return changed.values.sorted { $0.id < $1.id }
    }

    /// Pushes a covered neighbour right, or down when below; chains push in turn. Members, the
    /// person's objects and islands never move.
    static func makingRoom(before: [String: CanvasObject], after known: [String: CanvasObject],
                           grown grownIDs: Set<String> = []) -> [CanvasObject] {
        var current = known
        var changed: [String: CanvasObject] = [:]
        func set(_ next: CanvasObject) {
            guard current[next.id] != next else { return }
            current[next.id] = next
            changed[next.id] = next
        }
        var pushers: [(id: String, old: BoardRect)] = known.values
            .filter { isContainer($0) || grownIDs.contains($0.id) }
            .compactMap { box in
                guard let old = before[box.id]?.frame, old != .zero, old.size != box.frame.size else { return nil }
                return (box.id, old)
            }
            .sorted { $0.id < $1.id }
        var rounds = 0
        while !pushers.isEmpty, rounds < known.count {
            rounds += 1
            let (id, old) = pushers.removeFirst()
            guard let box = current[id] else { continue }
            let grown = box.frame
            // Beside the right edge, or below on an older board.
            let drop = grown.maxY - old.maxY
            let shift = grown.maxX - old.maxX
            if drop != 0 || shift != 0, isContainer(box) || grownIDs.contains(id) {
                for note in current.values.sorted(by: { $0.id < $1.id })
                where note.kind == .note && note.parentID == id {
                    var next = note
                    if note.frame.minX >= old.maxX {
                        next.frame.origin.x += shift
                    } else if note.frame.minY >= old.maxY {
                        next.frame.origin.y += drop
                    }
                    guard next.frame != note.frame else { continue }
                    set(next)
                    // A note that moved with its box pushes what it now covers, as the box does.
                    if note.frame != .zero { pushers.append((note.id, note.frame)) }
                }
            }
            let carried = Set(members(of: id, in: current).map(\.id))
            for other in current.values.sorted(by: { $0.id < $1.id }) {
                // Only top-level objects are pushed; nested things and notes move with their owner.
                let attached = other.parentID.map { current[$0] != nil } ?? false
                guard other.id != id, !carried.contains(other.id), !attached, other.kind != .edge,
                      other.kind != .island, !other.createdByPerson, other.frame != .zero,
                      other.frame.intersects(grown), !other.frame.intersects(old)
                else { continue }
                var target = other.frame.origin
                if other.frame.minY >= old.maxY {
                    target.y = grown.maxY + LayoutMetrics.vGap / 2
                } else {
                    target.x = grown.maxX + LayoutMetrics.hGap
                }
                let start = other.frame
                for moved in moved(other, by: DrawOperation(op: DrawOperation.move, id: other.id,
                                                            x: target.x, y: target.y), in: current) {
                    set(moved)
                }
                pushers.append((other.id, start))
            }
        }
        return changed.values.sorted { $0.id < $1.id }
    }

    static func repacked(_ containerID: String, in known: [String: CanvasObject]) -> [CanvasObject] {
        var current = known
        var changed: [String: CanvasObject] = [:]
        for next in pack(containerID, appending: nil, in: known) where current[next.id] != next {
            current[next.id] = next
            changed[next.id] = next
        }
        notesFollow(changed: &changed, original: known, current: &current)
        return changed.values.sorted { $0.id < $1.id }
    }

    /// Slides notes drawn or moved this batch, or whose anchor moved, right until they cover no
    /// shape.
    static func settledNotes(in known: [String: CanvasObject],
                             before: [String: CanvasObject]) -> [CanvasObject] {
        func touched(_ note: CanvasObject) -> Bool {
            guard let old = before[note.id] else { return true }
            if old.frame != note.frame { return true }
            guard let parent = note.parentID else { return false }
            return before[parent]?.frame != known[parent]?.frame
        }
        let candidates = known.values
            .filter { $0.kind == .note && !$0.createdByPerson && touched($0) }
            .sorted { $0.id < $1.id }
        guard !candidates.isEmpty else { return [] }
        let candidateIDs = Set(candidates.map(\.id))
        var obstacles = known.values
            .filter { !candidateIDs.contains($0.id) && $0.kind != .edge && $0.kind != .island
                && $0.frame.width > 0 && $0.frame.height > 0 }
            .map(\.frame)
        var out: [CanvasObject] = []
        for note in candidates {
            // A note keeps `noteGap` clear of others, so it does not read as part of the box beside
            // it.
            let frame = LayeredLayout.slideRight(note.frame, avoiding: obstacles, gap: DrawPlanner.noteGap)
            obstacles.append(frame)
            guard frame != note.frame else { continue }
            Trace.line("note settled id=\(note.id) from=\(Int(note.frame.minX)),\(Int(note.frame.minY))"
                       + " to=\(Int(frame.minX)),\(Int(frame.minY))")
            var moved = note
            moved.frame = frame
            out.append(moved)
        }
        return out
    }

    private static func notesFollow(changed: inout [String: CanvasObject], original: [String: CanvasObject],
                                    current: inout [String: CanvasObject]) {
        for moved in changed.values where moved.kind != .note {
            guard let before = original[moved.id] else { continue }
            let dx = moved.frame.minX - before.frame.minX
            let dy = moved.frame.minY - before.frame.minY
            guard dx != 0 || dy != 0 else { continue }
            for note in current.values where note.kind == .note && note.parentID == moved.id && changed[note.id] == nil {
                var shifted = note
                shifted.frame = note.frame.offsetBy(dx: dx, dy: dy)
                current[note.id] = shifted
                changed[note.id] = shifted
            }
        }
    }

    /// Members keep their slot order; `appending` joins at the end.
    private static func pack(_ containerID: String, appending: String?, before: String? = nil,
                             in known: [String: CanvasObject]) -> [CanvasObject] {
        guard let box = known[containerID] else { return [] }
        var row = members(of: containerID, in: known).filter { $0.id != appending }
        if let appending, let arrived = known[appending] {
            row.insert(arrived, at: before.flatMap { id in row.firstIndex { $0.id == id } } ?? row.endIndex)
        }
        let fixed = row.filter(\.createdByPerson)
        let pad = LayoutMetrics.containerPadding
        let top = box.frame.minY + LayoutMetrics.labelBand(for: box.label)
        var x = box.frame.minX + pad
        var right = box.frame.minX + pad - slotGap
        var bottom = top
        var out: [CanvasObject] = []
        for member in row where !member.createdByPerson {
            var placed = member
            placed.frame.origin = BoardPoint(x: x, y: top)
            while let blocker = fixed.first(where: { $0.frame.intersects(placed.frame) }) {
                placed.frame.origin.x = blocker.frame.maxX + slotGap
            }
            x = placed.frame.maxX + slotGap
            right = max(right, placed.frame.maxX)
            bottom = max(bottom, placed.frame.maxY)
            out.append(placed)
        }
        for member in fixed {
            right = max(right, member.frame.maxX)
            bottom = max(bottom, member.frame.maxY)
        }
        var grown = box
        // Wide enough for its label on the lines the band was sized for.
        let labelWidth = ElementMapping.wrapLabel(box.label ?? "").map(ElementMapping.labelWidth).max() ?? 0
        grown.frame.size.width = max(box.frame.width, right + pad - box.frame.minX,
                                     Double(labelWidth + 2 * ElementMapping.labelInset))
        grown.frame.size.height = max(box.frame.height, bottom + pad - box.frame.minY)
        return out + [grown]
    }
}

/// What each container holds, front first, and each element's walk state.
public struct WhiteboardWalk: Equatable, Sendable {
    public var holds: [String: [String]]
    /// `normal` is left out.
    public var states: [String: WalkStyle]

    public init(holds: [String: [String]] = [:], states: [String: WalkStyle] = [:]) {
        self.holds = holds
        self.states = states
    }

    public init(objects: [CanvasObject]) {
        let known = Dictionary(objects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var holds: [String: [String]] = [:]
        for object in objects where WalkLayout.isContainer(object) {
            holds[object.id] = WalkLayout.members(of: object.id, in: known).map(\.id)
        }
        var states: [String: WalkStyle] = [:]
        for object in objects {
            if let state = WalkStyle(style: object.style), state != .normal { states[object.id] = state }
        }
        self.init(holds: holds, states: states)
    }

    public func container(of id: String) -> String? {
        holds.first { $0.value.contains(id) }?.key
    }
}

extension CanvasObject {
    /// Lock only what the person drew: only the island lift mints `user-` ids, and a drag of
    /// Canvas's drawing must not lock it.
    var createdByPerson: Bool { id.hasPrefix(ElementMapping.mintedID(for: "")) }
}
