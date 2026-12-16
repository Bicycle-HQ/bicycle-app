import CoreGraphics
import Foundation

/// The head map is fitted from a separate head-turn pass. `heldOutError` (refit without the dot) is
/// the honest accuracy figure; `fitError` is optimistic.
public struct GazeCalibration: Codable, Equatable, Sendable {

    public struct Dot: Sendable {
        public var target: CGPoint
        public var samples: [GazeFeatures]

        public init(target: CGPoint, samples: [GazeFeatures]) {
            self.target = target
            self.samples = samples
        }
    }

    /// In points.
    public struct DotError: Codable, Equatable, Sendable {
        public var target: CGPoint
        public var fitError: Double
        public var heldOutError: Double
    }

    public struct Mapped: Equatable, Sendable {
        public var point: CGPoint
        public var usedEyes: Bool
        public var confidence: Double
    }

    struct AffineMap: Codable, Equatable, Sendable {
        var ax, bx, cx, ay, by, cy: Double

        func apply(_ input: CGPoint) -> CGPoint {
            let u = Double(input.x), v = Double(input.y)
            return CGPoint(x: ax * u + bx * v + cx, y: ay * u + by * v + cy)
        }

        /// Nil when the inputs do not span a plane.
        static func fit(_ pairs: [(CGPoint, CGPoint)]) -> AffineMap? {
            guard pairs.count >= 3 else { return nil }
            var ata = [[Double]](repeating: [0, 0, 0], count: 3)
            var atx = [0.0, 0.0, 0.0]
            var aty = [0.0, 0.0, 0.0]
            for (input, target) in pairs {
                let row = [Double(input.x), Double(input.y), 1]
                for i in 0..<3 {
                    for j in 0..<3 { ata[i][j] += row[i] * row[j] }
                    atx[i] += row[i] * Double(target.x)
                    aty[i] += row[i] * Double(target.y)
                }
            }
            guard let px = solve3(ata, atx), let py = solve3(ata, aty) else { return nil }
            return AffineMap(ax: px[0], bx: px[1], cx: px[2], ay: py[0], by: py[1], cy: py[2])
        }

        private static func solve3(_ m: [[Double]], _ b: [Double]) -> [Double]? {
            func det(_ a: [[Double]]) -> Double {
                a[0][0] * (a[1][1] * a[2][2] - a[1][2] * a[2][1])
                    - a[0][1] * (a[1][0] * a[2][2] - a[1][2] * a[2][0])
                    + a[0][2] * (a[1][0] * a[2][1] - a[1][1] * a[2][0])
            }
            let d = det(m)
            let scale = m.flatMap { $0 }.map(abs).max() ?? 1
            guard abs(d) > 1e-12 * pow(max(scale, 1e-12), 3) else { return nil }
            return (0..<3).map { column in
                var replaced = m
                for row in 0..<3 { replaced[row][column] = b[row] }
                return det(replaced) / d
            }
        }
    }

    var eyeMap: AffineMap
    var headMap: AffineMap?
    public private(set) var dotErrors: [DotError]

    static let headConfidenceFactor = 0.5

    /// Centre plus four points 10 % in from the corners, top-left origin.
    public static func dotTargets(in screen: CGRect) -> [CGPoint] {
        let dx = screen.width * 0.1, dy = screen.height * 0.1
        return [
            CGPoint(x: screen.midX, y: screen.midY),
            CGPoint(x: screen.minX + dx, y: screen.minY + dy),
            CGPoint(x: screen.maxX - dx, y: screen.minY + dy),
            CGPoint(x: screen.maxX - dx, y: screen.maxY - dy),
            CGPoint(x: screen.minX + dx, y: screen.maxY - dy),
        ]
    }

    /// Nil when fewer than three dots have pupils; a head map that does not fit is left out.
    public static func fit(_ dots: [Dot], headDots: [Dot] = []) -> GazeCalibration? {
        let withEyes = dots.filter { $0.samples.contains { $0.eye != nil } }
        guard let eyeMap = eyeFit(withEyes) else { return nil }
        var calibration = GazeCalibration(eyeMap: eyeMap, headMap: headFit(headDots), dotErrors: [])
        calibration.dotErrors = withEyes.indices.map { index in
            let dot = withEyes[index]
            var others = withEyes
            others.remove(at: index)
            let heldOut = eyeFit(others).map { Self.error($0, at: dot) } ?? .infinity
            return DotError(target: dot.target, fitError: Self.error(eyeMap, at: dot), heldOutError: heldOut)
        }
        return calibration
    }

    private static func eyeFit(_ dots: [Dot]) -> AffineMap? {
        guard dots.count >= 3 else { return nil }
        return AffineMap.fit(dots.flatMap { dot in dot.samples.compactMap { $0.eye }.map { ($0, dot.target) } })
    }

    private static func headFit(_ dots: [Dot]) -> AffineMap? {
        let usable = dots.filter { !$0.samples.isEmpty }
        guard usable.count >= 3 else { return nil }
        return AffineMap.fit(usable.flatMap { dot in dot.samples.map { ($0.head, dot.target) } })
    }

    private static func error(_ map: AffineMap, at dot: Dot) -> Double {
        let predicted = map.apply(mean(dot.samples.compactMap(\.eye)))
        return Double(hypot(predicted.x - dot.target.x, predicted.y - dot.target.y))
    }

    private static func mean(_ points: [CGPoint]) -> CGPoint {
        let count = CGFloat(max(points.count, 1))
        return CGPoint(x: points.map(\.x).reduce(0, +) / count, y: points.map(\.y).reduce(0, +) / count)
    }

    /// Nil when the pupils are lost and there is no head map.
    public func screenPoint(for features: GazeFeatures) -> Mapped? {
        if let eye = features.eye {
            return Mapped(point: eyeMap.apply(eye), usedEyes: true, confidence: features.confidence)
        }
        guard let headMap else { return nil }
        return Mapped(point: headMap.apply(features.head), usedEyes: false,
                      confidence: features.confidence * Self.headConfidenceFactor)
    }

    public var meanFitError: Double {
        dotErrors.isEmpty ? 0 : dotErrors.map(\.fitError).reduce(0, +) / Double(dotErrors.count)
    }

    public var meanHeldOutError: Double {
        dotErrors.isEmpty ? 0 : dotErrors.map(\.heldOutError).reduce(0, +) / Double(dotErrors.count)
    }

    public var summary: String {
        let dots = dotErrors.enumerated().map { index, error in
            "dot\(index + 1)@(\(Int(error.target.x)),\(Int(error.target.y))) fit=\(Int(error.fitError.rounded()))pt"
                + " heldOut=\(Int(error.heldOutError.rounded()))pt"
        }
        return dots.joined(separator: " ")
            + " mean fit=\(Int(meanFitError.rounded()))pt heldOut=\(Int(meanHeldOutError.rounded()))pt"
            + (headMap == nil ? " (no head-tilt fallback)" : "")
    }
}

public final class GazeCalibrationStore {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    private static func key(_ display: String) -> String { "gazeCalibration.\(display)" }

    public func save(_ calibration: GazeCalibration, display: String) {
        guard let data = try? JSONEncoder().encode(calibration) else { return }
        defaults.set(data, forKey: Self.key(display))
    }

    public func load(display: String) -> GazeCalibration? {
        guard let data = defaults.data(forKey: Self.key(display)) else { return nil }
        return try? JSONDecoder().decode(GazeCalibration.self, from: data)
    }
}
