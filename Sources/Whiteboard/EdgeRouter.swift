import Base
import Foundation

/// Routes each edge through the first shape that crosses no box: straight, between rows, then a
/// side lane. A label's centre is the arrow's middle point, since Excalidraw centres a bound label
/// there.
enum EdgeRouter {
    struct Result {
        /// Absolute, start first. A labelled path has an odd count; its middle point is the label's centre.
        var paths: [String: [BoardPoint]] = [:]
    }

    static let laneGap: Double = 24
    static let labelGap: Double = 6

    /// Excalidraw 0.18.1 pads the blanked box by BOUND_TEXT_PADDING.
    static let labelMaskPadding = Double(ElementMapping.boundTextPadding)
    /// The head (~15pt) plus clear line.
    static let minVisibleEnd: Double = 32
    static let labelSeparation: Double = 8
    /// One label's height: with less, two labels on one row read as one phrase.
    static let labelRowSeparation = ElementMapping.labelHeight

    /// Magnitudes set the relaxation order, hardest first; the point costs below are preferences.
    private enum LabelCost {
        static let onLabel: Double = 1_000_000
        static let onBox: Double = 100_000
        static let shortEnd: Double = 10_000
        static let shortEndPerPoint: Double = 100
        static let overArrow: Double = 1000
        static let closeOnRow: Double = 500
        static let perPointAlong: Double = 0.25
        /// Less than `perPointAlong`: a label never leaves its arrow's middle just to line up.
        static let perPointOffRow: Double = 0.2
    }

    static func labelBox(_ label: String, centeredOn center: BoardPoint) -> BoardRect {
        let width = Double(max(ElementMapping.labelWidth(label), 0))
        let height = Double(ElementMapping.labelHeight)
        return BoardRect(x: center.x - width / 2, y: center.y - height / 2, width: width, height: height)
    }

    private struct Pending {
        var id: String
        var from: String
        var label: String
        var path: [BoardPoint]
    }

    static func route(_ objects: [CanvasObject], framesByID: [String: BoardRect]) -> Result {
        var result = Result()
        let gap = Double(ElementMapping.bindingGap)
        let parents = Dictionary(objects.compactMap { object in object.parentID.map { (object.id, $0) } },
                                 uniquingKeysWith: { first, _ in first })
        func ancestors(of id: String) -> Set<String> {
            var out = Set<String>()
            var cursor = parents[id]
            while let next = cursor, out.insert(next).inserted { cursor = parents[next] }
            return out
        }
        let boxes: [(id: String, frame: BoardRect)] = objects
            .filter { ($0.kind == .node || $0.kind == .note) && !$0.hidden && $0.frame != .zero }
            .map { ($0.id, $0.frame) }

        var pending: [Pending] = []
        var leftLanes: [(top: Double, bottom: Double, minX: Double)] = []
        var rightLanes: [(top: Double, bottom: Double, maxX: Double)] = []
        // A second stub at the same height is offset like a second lane.
        var stubs: [(y: Double, minX: Double, maxX: Double)] = []

        func routeOne(_ object: CanvasObject, avoiding labels: [BoardRect]) {
            guard let edge = object.edge, edge.from != edge.to,
                  let from = framesByID[edge.from], let to = framesByID[edge.to],
                  from != .zero, to != .zero else { return }
            let labelled = edge.drawnLabel != nil
            let skip = ancestors(of: edge.from).union(ancestors(of: edge.to)).union([edge.from, edge.to])
            let obstacles = boxes.filter { !skip.contains($0.id) }.map(\.frame) + labels
            func crossings(_ points: [BoardPoint]) -> Int { crossingCount(points, obstacles) }
            func take(_ points: [BoardPoint]) {
                result.paths[object.id] = points
                if let label = edge.drawnLabel {
                    pending.append(Pending(id: object.id, from: edge.from, label: label, path: points))
                }
            }
            var tried: [[BoardPoint]] = []

            let (start, end) = ElementMapping.boundaryEndpoints(from: from, to: to, gap: Double(gap))
            if crossings([start, end]) == 0 { return take([start, end]) }
            tried.append([start, end])

            // The label goes on the middle (across) segment.
            if to.minY > from.maxY || to.maxY < from.minY {
                let down = to.minY > from.maxY
                let space = down ? to.minY - from.maxY : from.minY - to.maxY
                let preferred = down ? to.minY - min(LayoutMetrics.vGap / 2, space / 2)
                                     : to.maxY + min(LayoutMetrics.vGap / 2, space / 2)
                let lanes = labelled ? [preferred] : laneHeights(preferred: preferred, from: from, to: to, down: down)
                for laneY in lanes {
                    let points = [
                        BoardPoint(x: from.midX, y: down ? from.maxY + gap : from.minY - gap),
                        BoardPoint(x: from.midX, y: laneY),
                        BoardPoint(x: to.midX, y: laneY),
                        BoardPoint(x: to.midX, y: down ? to.minY - gap : to.maxY + gap),
                    ]
                    if crossings(points) == 0 { return take(points) }
                    tried.append(points)
                }
            }

            // A labelled lane runs out far enough that half the label clears the boxes. Leaving by
            // top or bottom takes 5 points, so only unlabelled edges use it.
            let halfLabel = edge.drawnLabel.map { labelBox($0, centeredOn: .zero).width / 2 } ?? 0
            let reach = max(laneGap, halfLabel + labelGap, minVisibleEnd + gap)
            func laneX(left: Bool, top: Double, bottom: Double) -> Double {
                let passed = (obstacles + [from, to]).filter { $0.maxY >= top && $0.minY <= bottom }
                if left {
                    var x = (passed.map(\.minX).min() ?? from.minX) - reach
                    for lane in leftLanes where lane.bottom >= top && lane.top <= bottom { x = min(x, lane.minX - reach) }
                    return x
                }
                var x = (passed.map(\.maxX).max() ?? from.maxX) + reach
                for lane in rightLanes where lane.bottom >= top && lane.top <= bottom { x = max(x, lane.maxX + reach) }
                return x
            }
            let away: Double = to.midY < from.midY ? 1 : -1
            let row = (obstacles + [from]).filter { $0.minY < from.maxY && $0.maxY > from.minY }
            let exitY = away > 0 ? from.maxY + gap : from.minY - gap
            let stubY = away > 0
                ? max((row.map(\.maxY).max() ?? from.maxY) + laneGap, exitY + minVisibleEnd)
                : min((row.map(\.minY).min() ?? from.minY) - laneGap, exitY - minVisibleEnd)

            var candidates: [(points: [BoardPoint], left: Bool, top: Double, bottom: Double, stub: Double?)] = []
            for left in [true, false] {
                let top = min(from.midY, to.midY), bottom = max(from.midY, to.midY)
                let x = laneX(left: left, top: top, bottom: bottom)
                let sideX = left ? from.minX - gap : from.maxX + gap
                let intoX = left ? to.minX - gap : to.maxX + gap
                candidates.append(([BoardPoint(x: sideX, y: from.midY), BoardPoint(x: x, y: from.midY),
                                    BoardPoint(x: x, y: to.midY), BoardPoint(x: intoX, y: to.midY)],
                                   left, top, bottom, nil))
                guard !labelled else { continue }
                var y = stubY
                func stubClashes(_ y: Double, _ x: Double) -> Bool {
                    stubs.contains { abs($0.y - y) < laneGap && $0.minX <= max(x, from.midX) && $0.maxX >= min(x, from.midX) }
                }
                var bx = x
                for _ in 0..<8 where stubClashes(y, bx) {
                    y += away * laneGap
                    bx = laneX(left: left, top: min(y, to.midY), bottom: max(y, to.midY))
                }
                let stubTop = min(y, to.midY), stubBottom = max(y, to.midY)
                bx = laneX(left: left, top: stubTop, bottom: stubBottom)
                candidates.append(([BoardPoint(x: from.midX, y: exitY), BoardPoint(x: from.midX, y: y),
                                    BoardPoint(x: bx, y: y), BoardPoint(x: bx, y: to.midY), BoardPoint(x: intoX, y: to.midY)],
                                   left, stubTop, stubBottom, y))
            }
            // Fewest crossings (labels count as boxes), then shortest, then left before right, (a) before (b).
            let side = candidates.enumerated().min { lhs, rhs in
                (crossings(lhs.element.points), length(lhs.element.points), lhs.offset)
                    < (crossings(rhs.element.points), length(rhs.element.points), rhs.offset)
            }!.element
            if !labelled, let fewest = tried.min(by: { crossings($0) < crossings($1) }),
               crossings(fewest) < crossings(side.points) {
                return take(fewest)
            }
            take(side.points)
            let laneAt = side.points[side.points.count - 2].x
            if side.left {
                leftLanes.append((side.top, side.bottom, laneAt - halfLabel))
            } else {
                rightLanes.append((side.top, side.bottom, laneAt + halfLabel))
            }
            if let y = side.stub {
                stubs.append((y, min(from.midX, laneAt), max(from.midX, laneAt)))
            }
        }

        // Labelled edges and their labels first; unlabelled edges then route around those labels too. No second pass.
        let edges = objects.filter { $0.kind == .edge }
        for object in edges where object.edge?.drawnLabel != nil { routeOne(object, avoiding: []) }
        let placed = placeLabels(pending, boxes: boxes.map(\.frame), paths: &result.paths)
        let pad = labelMaskPadding + labelSeparation
        let labelObstacles = placed.map { $0.insetBy(dx: -pad, dy: -pad) }
        for object in edges where object.edge?.drawnLabel == nil { routeOne(object, avoiding: labelObstacles) }
        return result
    }

    /// Only heights that leave both vertical ends `minVisibleEnd` long.
    private static func laneHeights(preferred: Double, from: BoardRect, to: BoardRect, down: Bool) -> [Double] {
        let gap = Double(ElementMapping.bindingGap)
        let low = (down ? from.maxY : to.maxY) + gap + minVisibleEnd
        let high = (down ? to.minY : from.minY) - gap - minVisibleEnd
        guard low <= high else { return [] }
        let towardSource: Double = down ? -1 : 1
        var out: [Double] = []
        if preferred >= low && preferred <= high { out.append(preferred) }
        for direction in [towardSource, -towardSource] {
            var y = preferred + direction * laneStep
            while y >= low && y <= high {
                out.append(y)
                y += direction * laneStep
            }
        }
        return out
    }

    static let laneStep: Double = 8

    private struct LabelSpot {
        var box: BoardRect
        var path: [BoardPoint]
        var cost: Double
    }

    private static let searchLimit = 20_000

    /// A group is settled together, cheapest arrangement by depth-first search; ties go to the first found.
    @discardableResult
    private static func placeLabels(_ pending: [Pending], boxes: [BoardRect],
                                    paths: inout [String: [BoardPoint]]) -> [BoardRect] {
        var order: [String] = []
        for edge in pending where !order.contains(edge.from) { order.append(edge.from) }
        var placed: [BoardRect] = []
        for from in order {
            let group = pending.filter { $0.from == from }
            let ids = Set(group.map(\.id))
            let otherArrows = paths.filter { !ids.contains($0.key) }.map(\.value)
            let spots = group.map { edge in
                labelSpots(edge, boxes: boxes, otherArrows: otherArrows, placed: placed)
                    .enumerated().sorted { ($0.element.cost, $0.offset) < ($1.element.cost, $1.offset) }
                    .map(\.element)
            }
            for (member, spot) in cheapestArrangement(spots).enumerated() {
                placed.append(spot.box)
                paths[group[member].id] = spot.path
            }
        }
        return placed
    }

    /// Bounded by `searchLimit`; a big group ends with the best found so far.
    private static func cheapestArrangement(_ spots: [[LabelSpot]]) -> [LabelSpot] {
        var best = spots.map { $0[0] }
        var bestCost = Double.infinity
        var steps = 0
        var chosen: [LabelSpot] = []
        func search(_ cost: Double) {
            guard chosen.count < spots.count else {
                if cost < bestCost { (best, bestCost) = (chosen, cost) }
                return
            }
            for spot in spots[chosen.count] {
                steps += 1
                if steps > searchLimit { return }
                // Sorted, so nothing further down can do better.
                if cost + spot.cost >= bestCost { return }
                let next = cost + chosen.reduce(spot.cost) { $0 + pairCost(spot, $1) }
                if next < bestCost {
                    chosen.append(spot)
                    search(next)
                    chosen.removeLast()
                }
            }
        }
        search(0)
        return best
    }

    private static func pairCost(_ a: LabelSpot, _ b: LabelSpot) -> Double {
        let clear = a.box.insetBy(dx: -labelSeparation, dy: -labelSeparation)
        var cost = abs(a.box.midY - b.box.midY) * LabelCost.perPointOffRow
        if clear.intersects(b.box) { cost += LabelCost.onLabel }
        if closeOnRow(a.box, b.box) { cost += LabelCost.closeOnRow }
        if crosses(a.path, b.box) { cost += LabelCost.overArrow }
        if crosses(b.path, a.box) { cost += LabelCost.overArrow }
        return cost
    }

    private static func closeOnRow(_ a: BoardRect, _ b: BoardRect) -> Bool {
        a.insetBy(dx: -labelRowSeparation, dy: 0).intersects(b)
    }

    /// Every spot lies on the segment, so inserting it leaves the arrow where it was.
    private static func labelSpots(_ edge: Pending, boxes: [BoardRect], otherArrows: [[BoardPoint]],
                                   placed: [BoardRect]) -> [LabelSpot] {
        let middle = edge.path.count / 2 - 1
        return labelCenters(edge.label, on: edge.path[middle], edge.path[middle + 1]).map { place in
            var path = edge.path
            path.insert(place.center, at: middle + 1)
            let box = labelBox(edge.label, centeredOn: place.center)
            let ends = visibleEnds(of: path, around: box)
            let shortfall = minVisibleEnd - min(ends.before, ends.after)
            let clear = box.insetBy(dx: -labelSeparation, dy: -labelSeparation)
            var cost = place.along * LabelCost.perPointAlong
            cost += Double(placed.filter(clear.intersects).count) * LabelCost.onLabel
            cost += Double(placed.filter { closeOnRow(box, $0) }.count) * LabelCost.closeOnRow
            cost += Double(boxes.filter(box.intersects).count) * LabelCost.onBox
            if shortfall > 0 { cost += LabelCost.shortEnd + shortfall * LabelCost.shortEndPerPoint }
            cost += Double(otherArrows.filter { crosses($0, box) }.count) * LabelCost.overArrow
            return LabelSpot(box: box, path: path, cost: cost)
        }
    }

    /// Each measured along the path from its own end to where it first meets the blanked box.
    static func visibleEnds(of path: [BoardPoint], around box: BoardRect) -> (before: Double, after: Double) {
        let mask = box.insetBy(dx: -labelMaskPadding, dy: -labelMaskPadding)
        func walk(_ points: [BoardPoint]) -> Double {
            var length: Double = 0
            for (a, b) in zip(points, points.dropFirst()) {
                let span = hypot(b.x - a.x, b.y - a.y)
                if let enters = clip(a, b, mask)?.enter { return length + enters * span }
                length += span
            }
            return length
        }
        return (walk(path), walk(path.reversed()))
    }

    private static func length(_ points: [BoardPoint]) -> Double {
        zip(points, points.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    }

    static func crossingCount(_ points: [BoardPoint], _ obstacles: [BoardRect]) -> Int {
        obstacles.filter { crosses(points, $0) }.count
    }

    private static func crosses(_ points: [BoardPoint], _ box: BoardRect) -> Bool {
        zip(points, points.dropFirst()).contains { segmentCrosses($0, $1, box) }
    }

    private static func labelCenters(_ label: String, on a: BoardPoint, _ b: BoardPoint)
        -> [(center: BoardPoint, along: Double)] {
        let size = labelBox(label, centeredOn: .zero).size
        let dx = b.x - a.x, dy = b.y - a.y
        let length = max((dx * dx + dy * dy).squareRoot(), 1)
        let ux = dx / length, uy = dy / length
        let mid = BoardPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let step = size.height + 4
        var out: [(center: BoardPoint, along: Double)] = []
        for k in [0, -1, 1, -2, 2, -3, 3] {
            let t = Double(k) * step
            guard abs(t) <= length / 2 || k == 0 else { continue }
            out.append((BoardPoint(x: mid.x + ux * t, y: mid.y + uy * t), abs(t)))
        }
        return out
    }

    /// Shrunk by a point, so touching an edge does not count.
    static func segmentCrosses(_ a: BoardPoint, _ b: BoardPoint, _ box: BoardRect) -> Bool {
        let r = box.insetBy(dx: 1, dy: 1)
        guard r.width > 0, r.height > 0, let span = clip(a, b, r) else { return false }
        return span.enter < span.exit
    }

    /// Liang–Barsky clipping; fractions along the segment.
    private static func clip(_ a: BoardPoint, _ b: BoardPoint, _ r: BoardRect) -> (enter: Double, exit: Double)? {
        var t0: Double = 0, t1: Double = 1
        let dx = b.x - a.x, dy = b.y - a.y
        let checks: [(Double, Double)] = [(-dx, a.x - r.minX), (dx, r.maxX - a.x), (-dy, a.y - r.minY), (dy, r.maxY - a.y)]
        for (p, q) in checks {
            if p == 0 {
                if q < 0 { return nil }
            } else {
                let t = q / p
                if p < 0 { if t > t1 { return nil }; t0 = max(t0, t) } else { if t < t0 { return nil }; t1 = min(t1, t) }
            }
        }
        return (t0, t1)
    }
}

extension CanvasObject.EdgePayload {
    /// An empty label is no label: a cleared arrow reads back as `""`.
    var drawnLabel: String? { edgeLabel.flatMap { $0.isEmpty ? nil : $0 } }
}
