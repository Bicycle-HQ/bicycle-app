import Base
import CoreGraphics
import Foundation

/// Casiez, Roussel and Vogel, CHI 2012: cutoff rises with speed. `minCutoff` (Hz) sets resting smoothness, `beta` the rise.
public struct OneEuroFilter: Sendable, Equatable {
    public var minCutoff: Double
    public var beta: Double
    public var derivativeCutoff: Double

    private var previous: Double?
    private var previousDerivative = 0.0
    private var previousTime: TimeInterval?

    public init(minCutoff: Double = 1.0, beta: Double = 0.0, derivativeCutoff: Double = 1.0) {
        self.minCutoff = minCutoff
        self.beta = beta
        self.derivativeCutoff = derivativeCutoff
    }

    private static func alpha(cutoff: Double, dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * cutoff)
        return 1 / (1 + tau / dt)
    }

    public mutating func filter(_ value: Double, at time: TimeInterval) -> Double {
        guard let previous, let previousTime else {
            self.previous = value
            self.previousTime = time
            previousDerivative = 0
            return value
        }
        let dt = max(time - previousTime, 1e-3)
        let derivative = (value - previous) / dt
        let smoothedDerivative = previousDerivative
            + Self.alpha(cutoff: derivativeCutoff, dt: dt) * (derivative - previousDerivative)
        let cutoff = minCutoff + beta * abs(smoothedDerivative)
        let smoothed = previous + Self.alpha(cutoff: cutoff, dt: dt) * (value - previous)
        self.previous = smoothed
        self.previousTime = time
        previousDerivative = smoothedDerivative
        return smoothed
    }

    public mutating func reset() {
        previous = nil
        previousTime = nil
        previousDerivative = 0
    }
}

/// `.away` and `.offScreen` reset the smoothing so a return is not dragged from the old position.
public struct GazeFilter: Sendable, Equatable {

    public enum Output: Sendable, Equatable {
        case gaze(GazeSample)
        case away
        case offScreen
    }

    public var screen: CGRect
    public var minConfidence: Double
    /// Kept small: a gaze well past the edge is a glance away, and treating it as an edge hit would pan the board.
    public var offScreenMargin: CGFloat

    private var x: OneEuroFilter
    private var y: OneEuroFilter

    public init(screen: CGRect, minConfidence: Double = 0.3, offScreenMargin: CGFloat = 40,
                minCutoff: Double = 0.6, beta: Double = 0.004) {
        self.screen = screen
        self.minConfidence = minConfidence
        self.offScreenMargin = offScreenMargin
        x = OneEuroFilter(minCutoff: minCutoff, beta: beta)
        y = OneEuroFilter(minCutoff: minCutoff, beta: beta)
    }

    public mutating func update(_ raw: GazeSample?, at time: TimeInterval) -> Output {
        guard let raw, raw.confidence >= minConfidence else {
            reset()
            return .away
        }
        guard screen.insetBy(dx: -offScreenMargin, dy: -offScreenMargin).contains(raw.point.cgPoint) else {
            reset()
            return .offScreen
        }
        let clamped = CGPoint(x: min(max(raw.point.x, screen.minX), screen.maxX),
                              y: min(max(raw.point.y, screen.minY), screen.maxY))
        let point = CGPoint(x: x.filter(Double(clamped.x), at: time), y: y.filter(Double(clamped.y), at: time))
        return .gaze(GazeSample(point: BoardPoint(point), confidence: raw.confidence, time: time))
    }

    public mutating func reset() {
        x.reset()
        y.reset()
    }
}
