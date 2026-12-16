import Foundation

public struct LaserTarget: Sendable, Equatable {
    public enum How: String, Sendable, Equatable {
        case circled, touched, underlined
    }

    public let id: String
    public let label: String
    public let how: How
    /// The island the item is drawn in; nil for an island itself.
    public let islandID: String?
    public let islandName: String?

    public init(id: String, label: String, how: How, islandID: String? = nil, islandName: String? = nil) {
        self.id = id
        self.label = label
        self.how = how
        self.islandID = islandID
        self.islandName = islandName
    }
}

/// What the laser's strokes pointed at. `confident` false: the screenshot goes with `targets` as hints.
public struct LaserResolution: Sendable, Equatable {
    public let targets: [LaserTarget]
    public let confident: Bool
    /// `ok`, or why it is not confident: `no_targets`, `ambiguous`,
    /// `web_island`, `island_content`, `island_not_live`, `island_unmapped`,
    /// `overlap`, `presented`.
    public let reason: String
    /// The island whose interior blocked it (a reach onto it, or a stroke it owns).
    public let blockerIslandID: String?
    /// Islands a stroke spilled onto and was not blocked by: id → share of that stroke's points.
    public let spill: [String: Double]
    /// Strokes that hit nothing, ignored because another stroke did.
    public let ignored: Int

    public init(targets: [LaserTarget], confident: Bool, reason: String, blockerIslandID: String? = nil,
                spill: [String: Double] = [:], ignored: Int = 0) {
        self.targets = targets
        self.confident = confident
        self.reason = reason
        self.blockerIslandID = blockerIslandID
        self.spill = spill
        self.ignored = ignored
    }
}

public struct LaserStrokeResult: Sendable, Equatable {
    public let hits: [LaserTarget]
    /// Why its hits are not sure (`no_targets`, `ambiguous`); nil = sure.
    public let reason: String?
    /// A blocker's reason when the stroke is blocked.
    public let blockedReason: String?
    public let blockerIslandID: String?
    public let spill: [String: Double]
    /// Trace diagnostics only: the stroke's board bounding box and point count.
    public var bounds: BoardRect?
    public var pointCount: Int
    /// Hit id -> share of the stroke's points on its frame. A circled hit is 1.00.
    public var coverage: [String: Double]
    /// Up to 3 candidates not hit, nearest first, with their gap in board units.
    public var near: [LaserNearMiss]

    public init(hits: [LaserTarget], reason: String? = nil, blockedReason: String? = nil,
                blockerIslandID: String? = nil, spill: [String: Double] = [:],
                bounds: BoardRect? = nil, pointCount: Int = 0, coverage: [String: Double] = [:],
                near: [LaserNearMiss] = []) {
        self.hits = hits
        self.reason = reason
        self.blockedReason = blockedReason
        self.blockerIslandID = blockerIslandID
        self.spill = spill
        self.bounds = bounds
        self.pointCount = pointCount
        self.coverage = coverage
        self.near = near
    }

    /// `circled`, `touched`, `underlined` (the hits' `how`) or `none`.
    public var kind: String { hits.first?.how.rawValue ?? "none" }
}

/// A candidate a stroke did not hit, and how far its frame was from the stroke's box.
public struct LaserNearMiss: Sendable, Equatable {
    public let id: String
    public let distance: Double
    public init(id: String, distance: Double) {
        self.id = id
        self.distance = distance
    }
}

public struct LaserCandidate: Sendable, Equatable {
    public let id: String
    public let label: String
    public let frame: BoardRect
    public let islandID: String?
    public let islandName: String?
    /// Only a loop round it names it (a touch inside an island points at something in it).
    public let circleOnly: Bool

    public init(id: String, label: String, frame: BoardRect, islandID: String? = nil,
                islandName: String? = nil, circleOnly: Bool = false) {
        self.id = id
        self.label = label
        self.frame = frame
        self.islandID = islandID
        self.islandName = islandName
        self.circleOnly = circleOnly
    }
}

/// A board region where a hit cannot be trusted; a stroke point inside one makes the resolution not confident.
public struct LaserBlocker: Sendable, Equatable {
    public let frame: BoardRect
    public let reason: String
    /// The island this region is the inside of; circling that whole island names it.
    public let islandID: String?

    public init(frame: BoardRect, reason: String, islandID: String? = nil) {
        self.frame = frame
        self.reason = reason
        self.islandID = islandID
    }
}

public enum LaserTargets {
    /// At most this many targets are named (as the sketch selection).
    public static let cap = 3
    /// A stroke whose bounding box is smaller than this (board units) is a dot.
    static let dotSize: Double = 6
    /// How far outside an item a touch still counts.
    static let touchMargin: Double = 4
    /// A stroke whose ends are this close, as a share of its diagonal, is closed.
    static let closedShare: Double = 0.15
    /// A touched top target must hold this share of the stroke's points.
    static let minCoverage: Double = 0.3
    /// A lone touched target with no other pointable item near may hold this little.
    static let loneCoverage: Double = 0.1
    /// How far (board units) other items must sit from the stroke's box for a lone low-coverage touch to count.
    static let clearance: Double = 12

    /// A stroke's share on an island it does not mostly sit in that is spill (ignored); more is a reach.
    public static let spillShare: Double = 0.15

    public static func resolve(strokes: [LaserStroke], candidates: [LaserCandidate],
                               blockers: [LaserBlocker] = []) -> LaserResolution {
        combine(strokes.filter { !$0.points.isEmpty }.map {
            resolveStroke($0, candidates: candidates, blockers: blockers)
        })
    }

    public static func combine(_ results: [LaserStrokeResult]) -> LaserResolution {
        var targets: [LaserTarget] = []
        for result in results {
            for hit in result.hits where !targets.contains(where: { $0.id == hit.id }) { targets.append(hit) }
        }
        var spill: [String: Double] = [:]
        for result in results {
            spill.merge(result.spill) { max($0, $1) }
        }
        var failure = results.first { !$0.hits.isEmpty && $0.reason != nil }?.reason
        if targets.count > cap {
            targets = Array(targets.prefix(cap))
            if failure == nil { failure = "ambiguous" }
        }
        if let blocked = results.first(where: { $0.blockedReason != nil }) {
            return LaserResolution(targets: targets, confident: false, reason: blocked.blockedReason!,
                                   blockerIslandID: blocked.blockerIslandID, spill: spill)
        }
        if targets.isEmpty {
            return LaserResolution(targets: targets, confident: false, reason: "no_targets", spill: spill)
        }
        let ignored = results.filter { $0.hits.isEmpty }.count
        if let failure {
            return LaserResolution(targets: targets, confident: false, reason: failure, spill: spill, ignored: ignored)
        }
        return LaserResolution(targets: targets, confident: true, reason: "ok", spill: spill, ignored: ignored)
    }

    /// One stroke: its hits, and whether a blocker makes it not confident.
    public static func resolveStroke(_ stroke: LaserStroke, candidates: [LaserCandidate],
                                     blockers: [LaserBlocker] = []) -> LaserStrokeResult {
        var result = resolveStrokeCore(stroke, candidates: candidates, blockers: blockers)
        let points = stroke.points
        guard !points.isEmpty else { return result }
        let box = bounds(points)
        result.bounds = box
        result.pointCount = points.count
        let byID = Dictionary(candidates.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for hit in result.hits {
            if hit.how == .circled { result.coverage[hit.id] = 1; continue }
            guard let candidate = byID[hit.id] else { continue }
            let frame = expanded(candidate.frame, by: touchMargin)
            result.coverage[hit.id] = Double(points.filter { contains(frame, $0) }.count) / Double(points.count)
        }
        let hitIDs = Set(result.hits.map(\.id))
        result.near = candidates.filter { !hitIDs.contains($0.id) }
            .map { LaserNearMiss(id: $0.id, distance: gap(box, $0.frame)) }
            .sorted { $0.distance != $1.distance ? $0.distance < $1.distance : $0.id < $1.id }
            .prefix(3).map { $0 }
        return result
    }

    /// Gap between two rects (0 when they touch or overlap).
    static func gap(_ a: BoardRect, _ b: BoardRect) -> Double {
        let dx = max(0, max(b.minX - a.maxX, a.minX - b.maxX))
        let dy = max(0, max(b.minY - a.maxY, a.minY - b.maxY))
        return (dx * dx + dy * dy).squareRoot()
    }

    static func resolveStrokeCore(_ stroke: LaserStroke, candidates: [LaserCandidate],
                                  blockers: [LaserBlocker]) -> LaserStrokeResult {
        let points = stroke.points
        guard !points.isEmpty else { return LaserStrokeResult(hits: [], reason: "no_targets") }
        let (hits, reason) = resolve(stroke: stroke, candidates: candidates)
        let circledIslands = Set(hits.filter { $0.how == .circled && $0.islandID == nil }.map(\.id))
        func blocked(_ blocker: LaserBlocker, spill: [String: Double] = [:]) -> LaserStrokeResult {
            LaserStrokeResult(hits: hits, reason: reason, blockedReason: blocker.reason,
                              blockerIslandID: blocker.islandID, spill: spill)
        }
        for blocker in blockers where blocker.islandID == nil {
            if points.contains(where: { contains(blocker.frame, $0) }) { return blocked(blocker) }
        }
        // Island frames: island blockers and island candidates (the sketch).
        var islandFrames: [(id: String, frame: BoardRect)] = blockers.compactMap { b in
            b.islandID.map { ($0, b.frame) }
        }
        for candidate in candidates where candidate.circleOnly && candidate.islandID == nil
            && !islandFrames.contains(where: { $0.id == candidate.id }) {
            islandFrames.append((candidate.id, candidate.frame))
        }
        func count(_ frame: BoardRect) -> Int { points.filter { contains(frame, $0) }.count }
        let islandBlockers = blockers.filter { $0.islandID != nil && !circledIslands.contains($0.islandID!) }
        // Ties go to a blocked island (fail open).
        let blockedIDs = Set(islandBlockers.compactMap(\.islandID))
        let owner = islandFrames.map { ($0.id, count($0.frame)) }.filter { $0.1 > 0 }.max { l, r in
            l.1 != r.1 ? l.1 < r.1 : (!blockedIDs.contains(l.0) && blockedIDs.contains(r.0))
        }?.0
        if let owner, let blocker = islandBlockers.first(where: { $0.islandID == owner }) {
            return blocked(blocker)
        }
        let box = bounds(points)
        let diagonal = (box.width * box.width + box.height * box.height).squareRoot()
        let closed = points.count >= 4 && diagonal > dotSize
            && distance(points.first!, points.last!) <= closedShare * diagonal
        var spill: [String: Double] = [:]
        for blocker in islandBlockers {
            let on = count(blocker.frame)
            guard on > 0 else { continue }
            let share = Double(on) / Double(points.count)
            let f = blocker.frame
            let probes = [BoardPoint(x: f.minX, y: f.minY), BoardPoint(x: f.maxX, y: f.minY),
                          BoardPoint(x: f.minX, y: f.maxY), BoardPoint(x: f.maxX, y: f.maxY),
                          BoardPoint(x: f.midX, y: f.midY)]
            let encloses = closed && probes.contains { inPolygon($0, points) }
            if share > spillShare || encloses { return blocked(blocker, spill: spill) }
            spill[blocker.islandID!] = share
        }
        return LaserStrokeResult(hits: hits, reason: reason, spill: spill)
    }

    /// One stroke's hits, ranked, and why they are not confident (nil = sure).
    static func resolve(stroke: LaserStroke, candidates: [LaserCandidate]) -> ([LaserTarget], String?) {
        let points = stroke.points
        let box = bounds(points)
        let diagonal = (box.width * box.width + box.height * box.height).squareRoot()
        func target(_ candidate: LaserCandidate, _ how: LaserTarget.How) -> LaserTarget {
            LaserTarget(id: candidate.id, label: candidate.label, how: how,
                        islandID: candidate.islandID, islandName: candidate.islandName)
        }

        // Circled: items whose centre is inside a closed stroke, and not far bigger than the loop.
        if points.count >= 4, diagonal > dotSize,
           distance(points.first!, points.last!) <= closedShare * diagonal {
            let loopArea = max(box.width * box.height, 1)
            let inside = candidates.filter { candidate in
                inPolygon(BoardPoint(x: candidate.frame.midX, y: candidate.frame.midY), points)
                    && candidate.frame.width * candidate.frame.height <= loopArea
            }
            let ranked = outermostDropped(inside, keepOutermost: true).sorted { lhs, rhs in
                let l = lhs.frame.width * lhs.frame.height, r = rhs.frame.width * rhs.frame.height
                return l > r
            }
            if ranked.isEmpty { return ([], "no_targets") }
            return (ranked.map { target($0, .circled) }, ranked.count > cap ? "ambiguous" : nil)
        }

        let pointable = candidates.filter { !$0.circleOnly }

        // Underlined: a long, flat stroke; the nearest item just above it.
        if box.width >= 20, box.height <= 0.25 * box.width {
            let above = pointable.compactMap { candidate -> (LaserCandidate, Double)? in
                let frame = candidate.frame
                let overlap = min(frame.maxX, box.maxX) - max(frame.minX, box.minX)
                guard overlap >= 0.5 * min(frame.width, box.width) else { return nil }
                let gap = box.midY - frame.maxY
                guard gap >= -touchMargin, gap <= max(40, frame.height) else { return nil }
                return (candidate, gap)
            }
            let nearest = above.min { $0.1 != $1.1 ? $0.1 < $1.1 : area($0.0) < area($1.0) }
            if let nearest {
                let level = above.filter { abs($0.1 - nearest.1) < 1 }.map(\.0)
                let inner = outermostDropped(level, keepOutermost: false)
                return (inner.prefix(cap).map { target($0, .underlined) }, inner.count > 1 ? "ambiguous" : nil)
            }
        }

        // Touched: items a stroke point falls on, ranked by share of the stroke, then the smallest.
        let scored = pointable.compactMap { candidate -> (LaserCandidate, Double)? in
            let frame = expanded(candidate.frame, by: touchMargin)
            let on = points.filter { contains(frame, $0) }.count
            return on == 0 ? nil : (candidate, Double(on) / Double(points.count))
        }
        let kept = Set(outermostDropped(scored.map(\.0), keepOutermost: false).map(\.id))
        let ranked = scored.filter { kept.contains($0.0.id) }.sorted { lhs, rhs in
            lhs.1 != rhs.1 ? lhs.1 > rhs.1 : area(lhs.0) < area(rhs.0)
        }
        guard let top = ranked.first else { return ([], "no_targets") }
        let lone = top.1 >= loneCoverage && ranked.count == 1
            && !pointable.contains { $0.id != top.0.id && gap($0.frame, box) < clearance }
        let reason: String? = ranked.count > cap || (top.1 < minCoverage && !lone) ? "ambiguous" : nil
        return (ranked.map { target($0.0, .touched) }, reason)
    }

    /// A container is named once: the inner hit wins, or the outer when `keepOutermost` (a loop round both).
    static func outermostDropped(_ hits: [LaserCandidate], keepOutermost: Bool) -> [LaserCandidate] {
        hits.filter { hit in
            !hits.contains { other in
                guard other.id != hit.id else { return false }
                return keepOutermost ? holds(other.frame, hit.frame) : holds(hit.frame, other.frame)
            }
        }
    }

    /// The board rect of an item drawn in an Excalidraw island. `titleBarPoints` is screen points. nil when an input is unusable.
    public static func islandBoardRect(scene: BoardRect, islandFrame: BoardRect, titleBarPoints: Double,
                                       islandZoom: Double, scrollX: Double, scrollY: Double,
                                       boardZoom: Double) -> BoardRect? {
        let inputs = [scene.origin.x, scene.origin.y, scene.size.width, scene.size.height,
                      islandFrame.origin.x, islandFrame.origin.y, titleBarPoints, islandZoom,
                      scrollX, scrollY, boardZoom]
        guard inputs.allSatisfy(\.isFinite), islandZoom > 0, boardZoom > 0, titleBarPoints >= 0 else { return nil }
        let scale = islandZoom / boardZoom
        let rect = BoardRect(x: islandFrame.origin.x + (scene.origin.x + scrollX) * scale,
                             y: islandFrame.origin.y + titleBarPoints / boardZoom + (scene.origin.y + scrollY) * scale,
                             width: scene.size.width * scale, height: scene.size.height * scale)
        let out = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height]
        return out.allSatisfy(\.isFinite) ? rect : nil
    }

    // MARK: - Geometry helpers

    static func bounds(_ points: [BoardPoint]) -> BoardRect {
        let xs = points.map(\.x), ys = points.map(\.y)
        let minX = xs.min() ?? 0, minY = ys.min() ?? 0
        return BoardRect(x: minX, y: minY, width: (xs.max() ?? 0) - minX, height: (ys.max() ?? 0) - minY)
    }

    static func distance(_ a: BoardPoint, _ b: BoardPoint) -> Double {
        ((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y)).squareRoot()
    }

    static func area(_ candidate: LaserCandidate) -> Double {
        candidate.frame.width * candidate.frame.height
    }

    /// Closed on all edges, unlike `BoardRect.contains`.
    static func contains(_ rect: BoardRect, _ point: BoardPoint) -> Bool {
        point.x >= rect.minX && point.x <= rect.maxX && point.y >= rect.minY && point.y <= rect.maxY
    }

    /// `outer` holds `inner` and is bigger.
    static func holds(_ outer: BoardRect, _ inner: BoardRect) -> Bool {
        outer.minX <= inner.minX && outer.minY <= inner.minY && outer.maxX >= inner.maxX
            && outer.maxY >= inner.maxY && outer.width * outer.height > inner.width * inner.height
    }

    static func expanded(_ rect: BoardRect, by margin: Double) -> BoardRect {
        BoardRect(x: rect.minX - margin, y: rect.minY - margin,
                  width: rect.width + 2 * margin, height: rect.height + 2 * margin)
    }

    /// Even-odd ray cast; the polygon is closed from its last point to its first.
    static func inPolygon(_ point: BoardPoint, _ polygon: [BoardPoint]) -> Bool {
        var inside = false
        var j = polygon.count - 1
        for i in polygon.indices {
            let a = polygon[i], b = polygon[j]
            if (a.y > point.y) != (b.y > point.y),
               point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            j = i
        }
        return inside
    }
}
