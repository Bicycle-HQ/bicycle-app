import CoreGraphics
import Foundation

/// Screen-edge bands always pan, even over a focused island; island top/bottom bands scroll it,
/// only when the gaze reads into them in a small step, never after a jump.
public struct GazeIntent: Sendable, Equatable {

    public struct Layout: Sendable, Equatable {
        /// Top-left origin.
        public var screen: CGRect
        public var island: CGRect?

        public init(screen: CGRect, island: CGRect?) {
            self.screen = screen
            self.island = island
        }
    }

    public enum ScrollDirection: Sendable, Equatable {
        case up
        case down
    }

    public enum Action: Sendable, Equatable {
        case none
        case scroll(ScrollDirection, speed: Double)
        /// `dx`/`dy` are -1, 0 or 1; right and down are positive.
        case pan(dx: Int, dy: Int, speed: Double)
    }

    public struct Tuning: Sendable, Equatable {
        public var dwell: TimeInterval = 0.4
        public var rampDuration: TimeInterval = 1.5
        public var minEdgeBand: CGFloat = 32
        public var edgeBandFraction: CGFloat = 0.04
        public var islandBandFraction: CGFloat = 0.15
        public var minIslandBand: CGFloat = 48
        public var maxIslandBand: CGFloat = 140
        public var maxEntryJump: CGFloat = 120
        public var hysteresis: CGFloat = 24
        public var minScrollSpeed: Double = 40
        public var maxScrollSpeed: Double = 360
        public var minPanSpeed: Double = 120
        public var maxPanSpeed: Double = 900

        public init() {}

        public func edgeBand(for screen: CGRect) -> CGFloat {
            max(minEdgeBand, min(screen.width, screen.height) * edgeBandFraction)
        }

        public func islandBand(for island: CGRect) -> CGFloat {
            min(maxIslandBand, max(minIslandBand, island.height * islandBandFraction))
        }
    }

    private enum Zone: Sendable, Equatable {
        case away
        case elsewhere
        case body
        case top
        case bottom
        case edge(dx: Int, dy: Int)
    }

    public var tuning: Tuning
    private var zone: Zone = .away
    private var zoneSince: TimeInterval = 0
    private var enteredByReading = false
    private var lastPoint: CGPoint?

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    public mutating func reset() {
        zone = .away
        enteredByReading = false
        lastPoint = nil
    }

    public mutating func update(_ point: CGPoint?, at time: TimeInterval, layout: Layout) -> Action {
        guard let point else {
            reset()
            return .none
        }
        let next = classify(point, layout: layout)
        if next != zone {
            let step = lastPoint.map { hypot($0.x - point.x, $0.y - point.y) } ?? .infinity
            enteredByReading = (next == .top || next == .bottom) && zone == .body && step <= tuning.maxEntryJump
            zone = next
            zoneSince = time
        }
        lastPoint = point

        let held = time - zoneSince
        guard held >= tuning.dwell - 1e-6 else { return .none }
        let ramp = min(1, max(0, (held - tuning.dwell) / tuning.rampDuration))

        switch zone {
        case let .edge(dx, dy):
            return .pan(dx: dx, dy: dy, speed: tuning.minPanSpeed + (tuning.maxPanSpeed - tuning.minPanSpeed) * ramp)
        case .top where enteredByReading:
            return .scroll(.up, speed: scrollSpeed(ramp))
        case .bottom where enteredByReading:
            return .scroll(.down, speed: scrollSpeed(ramp))
        default:
            return .none
        }
    }

    private func scrollSpeed(_ ramp: Double) -> Double {
        tuning.minScrollSpeed + (tuning.maxScrollSpeed - tuning.minScrollSpeed) * ramp
    }

    // MARK: - Zones

    private func classify(_ point: CGPoint, layout: Layout) -> Zone {
        if let kept = keptZone(point, layout: layout) { return kept }
        let edge = edgeDirection(point, screen: layout.screen, band: tuning.edgeBand(for: layout.screen))
        if edge.dx != 0 || edge.dy != 0 { return .edge(dx: edge.dx, dy: edge.dy) }
        guard let island = layout.island, island.contains(point) else { return .elsewhere }
        let band = tuning.islandBand(for: island)
        if point.y <= island.minY + band { return .top }
        if point.y >= island.maxY - band { return .bottom }
        return .body
    }

    private func keptZone(_ point: CGPoint, layout: Layout) -> Zone? {
        let slack = tuning.hysteresis
        switch zone {
        case .edge:
            let widened = edgeDirection(point, screen: layout.screen, band: tuning.edgeBand(for: layout.screen) + slack)
            let current = Zone.edge(dx: widened.dx, dy: widened.dy)
            return current == zone ? zone : nil
        case .top, .bottom:
            guard let island = layout.island else { return nil }
            // A real edge still wins over a kept island band.
            let edge = edgeDirection(point, screen: layout.screen, band: tuning.edgeBand(for: layout.screen))
            guard edge.dx == 0, edge.dy == 0 else { return nil }
            guard point.x >= island.minX - slack, point.x <= island.maxX + slack else { return nil }
            let band = tuning.islandBand(for: island)
            if zone == .top, point.y >= island.minY - slack, point.y <= island.minY + band + slack { return .top }
            if zone == .bottom, point.y >= island.maxY - band - slack, point.y <= island.maxY + slack { return .bottom }
            return nil
        default:
            return nil
        }
    }

    private func edgeDirection(_ point: CGPoint, screen: CGRect, band: CGFloat) -> (dx: Int, dy: Int) {
        let dx = point.x <= screen.minX + band ? -1 : (point.x >= screen.maxX - band ? 1 : 0)
        let dy = point.y <= screen.minY + band ? -1 : (point.y >= screen.maxY - band ? 1 : 0)
        return (dx, dy)
    }
}
