import Base
import Foundation

/// Refits a saved board to fresh-layout rules on open; only moves or widens, never resizes the
/// person's shapes. Idempotent; an unsettled refit returns nothing.
public enum BoardRefit {
    static let tolerance: Double = 0.001

    /// Matches render: wrapped lines plus padding for a box; Excalidraw's inner text box for a diamond.
    static func holdsLabel(_ object: CanvasObject, in frame: BoardRect) -> Bool {
        let label = object.label ?? ""
        guard !label.isEmpty else { return true }
        let slack = Double(tolerance)
        if object.kind == .node && object.style.shape == DrawPlanner.decisionShape {
            let width = ElementMapping.diamondTextWidth(in: Double(frame.width))
            let lines = ElementMapping.wrapLabel(label, maxWidth: width)
            return (lines.map(ElementMapping.labelWidth).max() ?? 0) <= width + slack
                && Double(lines.count) * ElementMapping.labelHeight
                    <= ElementMapping.diamondTextHeight(in: Double(frame.height)) + slack
        }
        let lines = ElementMapping.wrapLabel(label, for: object.kind)
        let width = (lines.map(ElementMapping.labelWidth).max() ?? 0) + 2 * ElementMapping.labelInset
        let height = Double(lines.count) * ElementMapping.labelHeight + 2 * Double(LayoutMetrics.notePadding)
        return Double(frame.width) >= width - slack && Double(frame.height) >= height - slack
    }

    public static func refit(_ objects: [CanvasObject], maxPasses: Int? = nil) -> [CanvasObject] {
        let byID = Dictionary(objects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shapes = objects.filter { ($0.kind == .node || $0.kind == .note || $0.kind == .text)
            && !$0.hidden && $0.frame != .zero }
        var frames = Dictionary(uniqueKeysWithValues: shapes.map { ($0.id, $0.frame) })
        var rootOf: [String: String] = [:]
        for shape in shapes {
            var cursor = shape.id
            var seen: Set<String> = [cursor]
            while let parent = byID[cursor]?.parentID, frames[parent] != nil, seen.insert(parent).inserted {
                cursor = parent
            }
            rootOf[shape.id] = cursor
        }
        func root(of id: String) -> String { rootOf[id] ?? id }
        let roots = shapes.map(\.id).filter { root(of: $0) == $0 }.sorted()
        var members: [String: [String]] = [:]
        for shape in shapes { members[root(of: shape.id), default: []].append(shape.id) }

        func move(_ unit: String, dx: Double, dy: Double) {
            for id in members[unit] ?? [] { frames[id] = frames[id]!.offsetBy(dx: dx, dy: dy) }
        }
        func inOrder() -> [String] {
            roots.sorted { a, b in
                let fa = frames[a]!, fb = frames[b]!
                return (fa.minY, fa.minX, a) < (fb.minY, fb.minX, b)
            }
        }

        let labelled = objects
            .filter { $0.kind == .edge && $0.edge?.drawnLabel != nil }
            .sorted { $0.id < $1.id }
            .compactMap(\.edge)
        let labelledFrom = Dictionary(grouping: labelled, by: \.from)
        let sources = labelledFrom.keys.sorted()

        var settled = false
        for _ in 0..<(maxPasses ?? 4 * roots.count + 8) {
            var changed = false

            for id in inOrder() {
                guard let object = byID[id],
                      LayoutMetrics.isSizedToLabel(object, parent: object.parentID.flatMap { byID[$0] }) else { continue }
                let old = frames[id]!
                guard !holdsLabel(object, in: old) else { continue }
                let fit = LayoutMetrics.fittedSize(for: object)
                let dx = max(fit.width - old.width, 0), dy = max(fit.height - old.height, 0)
                guard dx > tolerance || dy > tolerance else { continue }
                for other in roots where other != id {
                    let frame = frames[other]!
                    if frame.minY >= old.maxY - tolerance {
                        move(other, dx: 0, dy: dy)
                    } else if frame.minY < old.maxY && frame.maxY > old.minY {
                        move(other, dx: frame.midX >= old.midX ? dx / 2 : -dx / 2, dy: 0)
                    }
                }
                let grownFrame = BoardRect(x: old.minX - dx / 2, y: old.minY, width: old.width + dx, height: old.height + dy)
                move(id, dx: grownFrame.minX - old.minX, dy: 0)
                frames[id] = grownFrame
                changed = true
            }

            // The right sibling moves with everything on its side from its row down, so its children stay under it.
            for from in sources {
                guard let source = frames[from] else { continue }
                let fed = (labelledFrom[from] ?? []).filter { frames[$0.to] != nil && frames[$0.to]!.minY >= source.maxY }
                    .sorted { (frames[$0.to]!.midX, $0.to) < (frames[$1.to]!.midX, $1.to) }
                for (left, right) in zip(fed, fed.dropFirst()) {
                    let l = frames[left.to]!, r = frames[right.to]!
                    guard l.minY < r.maxY && l.maxY > r.minY else { continue }
                    let short = LayoutMetrics.siblingSpacing(left.edgeLabel!, right.edgeLabel!,
                                                             separation: EdgeRouter.labelSeparation)
                        - (r.midX - l.midX)
                    guard short > tolerance else { continue }
                    let target = root(of: right.to), stays = root(of: left.to)
                    guard target != stays else { continue }
                    let split = (l.midX + r.midX) / 2
                    for other in roots where other != stays && other != root(of: from) {
                        let frame = frames[other]!
                        if other == target || (frame.maxY > r.minY + tolerance && frame.midX > split) {
                            move(other, dx: short, dy: 0)
                        }
                    }
                    changed = true
                }
            }

            for edge in labelled {
                guard let from = frames[edge.from], let to = frames[edge.to], to.minY >= from.maxY else { continue }
                let short = LayoutMetrics.rowGap(forEdgeLabel: edge.edgeLabel) - (to.minY - from.maxY)
                guard short > tolerance else { continue }
                let source = root(of: edge.from), target = root(of: edge.to)
                guard source != target else { continue }
                for other in roots where other != source
                    && (other == target || frames[other]!.minY >= to.minY - tolerance) {
                    move(other, dx: 0, dy: short)
                }
                changed = true
            }

            if !changed { settled = true; break }
        }
        guard settled else { return [] }

        return objects.compactMap { object in
            guard let frame = frames[object.id], frame != object.frame else { return nil }
            var next = object
            next.frame = frame
            return next
        }.sorted { $0.id < $1.id }
    }
}
