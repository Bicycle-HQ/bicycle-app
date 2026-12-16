import Foundation
import Base

/// Built by the coordinator; views only read it.
public struct TaskArea: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let label: String
    public let status: BoardTask.AreaStatus
    /// Canvas coordinates.
    public let rect: BoardRect
    public let slot: Int
    public let islandIDs: [String]
    /// The board shows "↔ <label>" by the Sketch.
    public let linksWhiteboard: Bool

    public init(id: UUID, label: String, status: BoardTask.AreaStatus, rect: BoardRect, slot: Int,
                islandIDs: [String], linksWhiteboard: Bool = false) {
        self.linksWhiteboard = linksWhiteboard
        self.id = id
        self.label = label
        self.status = status
        self.rect = rect
        self.slot = slot
        self.islandIDs = islandIDs
    }

    public var title: String { label + " · " + status.rawValue }
}

/// A task's first island is placed like any island, then stepped right until its padded area is clear.
public enum TaskAreaLayout {
    public static let padding: Double = 24
    public static let labelBand: Double = 36
    public static let clearance: Double = 24
    public static let islandGap: Double = 40

    public static func area(around frames: [BoardRect]) -> BoardRect? {
        guard let bounds = union(frames) else { return nil }
        return BoardRect(x: bounds.minX - padding, y: bounds.minY - padding - labelBand,
                      width: bounds.width + 2 * padding, height: bounds.height + 2 * padding + labelBand)
    }

    static func isClear(_ frames: [BoardRect], of others: [BoardRect]) -> Bool {
        guard let area = area(around: frames)?.insetBy(dx: -clearance, dy: -clearance) else { return true }
        return !others.contains { area.intersects($0.insetBy(dx: 1, dy: 1)) }
    }

    public typealias GuardTrip = (_ blocker: BoardRect?, _ fallback: BoardRect) -> Void

    /// After 400 unclear steps, a new row below all content (stepping on reached 16,000 pt to the right).
    public static func placeFirst(size: BoardSize, islands: [BoardRect], areas: [BoardRect],
                                  onGuardTrip: GuardTrip? = nil) -> BoardRect {
        let blockers = islands + areas
        var frame = IslandPlacer.place(size: size, parent: nil, occupied: blockers)
        var guardCount = 0
        while !isClear([frame], of: blockers), guardCount < 400 {
            frame.origin.x += islandGap
            guardCount += 1
        }
        guard isClear([frame], of: blockers) else {
            let fallback = rowBelow(blockers, size: size, x: IslandPlacer.origin.x)
            onGuardTrip?(firstBlocker([frame], of: blockers), fallback)
            return fallback
        }
        return frame
    }

    public static func placeNext(size: BoardSize, own: [BoardRect], others: [BoardRect],
                                 onGuardTrip: GuardTrip? = nil) -> BoardRect {
        guard let bounds = union(own) else {
            return placeFirst(size: size, islands: others, areas: [], onGuardTrip: onGuardTrip)
        }
        let all = own + others
        func fits(_ frame: BoardRect) -> Bool {
            !all.contains { frame.intersects($0.insetBy(dx: 1, dy: 1)) } && isClear(own + [frame], of: others)
        }
        let topRow = own.filter { $0.minY < bounds.minY + islandGap }
        let rightmost = topRow.max(by: { $0.maxX < $1.maxX }) ?? bounds
        let right = BoardRect(x: rightmost.maxX + islandGap, y: bounds.minY, width: size.width, height: size.height)
        if fits(right) { return right }
        var below = BoardRect(x: bounds.minX, y: bounds.maxY + islandGap, width: size.width, height: size.height)
        for _ in 0..<50 {
            if fits(below) { return below }
            below.origin.y += size.height + islandGap
        }
        var far = right
        var guardCount = 0
        while !fits(far), guardCount < 400 {
            far.origin.x += islandGap
            guardCount += 1
        }
        guard fits(far) else {
            let underOwn = BoardRect(x: bounds.minX, y: bounds.maxY + islandGap, width: size.width, height: size.height)
            let fallback = !all.contains { underOwn.intersects($0.insetBy(dx: 1, dy: 1)) }
                && isClear([underOwn], of: others)
                ? underOwn
                : rowBelow(all, size: size, x: IslandPlacer.origin.x)
            onGuardTrip?(firstBlocker(own + [far], of: others), fallback)
            return fallback
        }
        return far
    }

    /// Clear of every rect in `content` by construction.
    static func rowBelow(_ content: [BoardRect], size: BoardSize, x: Double) -> BoardRect {
        guard let bounds = union(content) else { return BoardRect(origin: IslandPlacer.origin, size: size) }
        return BoardRect(x: x, y: bounds.maxY + clearance + padding + labelBand, width: size.width, height: size.height)
    }

    static func firstBlocker(_ frames: [BoardRect], of others: [BoardRect]) -> BoardRect? {
        guard let area = area(around: frames)?.insetBy(dx: -clearance, dy: -clearance) else { return nil }
        return others.first { area.intersects($0.insetBy(dx: 1, dy: 1)) }
    }

    static func union(_ frames: [BoardRect]) -> BoardRect? {
        guard var bounds = frames.first else { return nil }
        for frame in frames.dropFirst() { bounds = bounds.union(frame) }
        return bounds
    }
}
