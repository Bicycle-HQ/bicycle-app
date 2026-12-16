import CoreGraphics
import Foundation
import Testing
@testable import Perceive

/// VOI-280. The 5-dot calibration: a least-squares fit from eye (and head)
/// features to a screen point, with the error at each dot measured so we
/// have a real accuracy figure.
@Suite("Gaze calibration")
struct GazeCalibrationTests {

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    /// A made-up linear eye: screen = (eye.x * 4000 + 720, eye.y * 3000 + 450).
    private func eye(for point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - 720) / 4000, y: (point.y - 450) / 3000)
    }

    /// A made-up head: yaw and pitch in radians, screen = (yaw * 2000 + 720, pitch * 1500 + 450).
    private func head(for point: CGPoint) -> CGPoint {
        CGPoint(x: (point.x - 720) / 2000, y: (point.y - 450) / 1500)
    }

    private func dots(noise: CGFloat = 0, withEyes: Bool = true) -> [GazeCalibration.Dot] {
        GazeCalibration.dotTargets(in: screen).enumerated().map { index, target in
            let samples = (0..<12).map { step -> GazeFeatures in
                let wobble = noise * CGFloat(((index * 7 + step * 3) % 5) - 2) / 2
                let jittered = CGPoint(x: target.x + wobble, y: target.y - wobble)
                return GazeFeatures(eye: withEyes ? eye(for: jittered) : nil, head: head(for: jittered), confidence: 0.9)
            }
            return GazeCalibration.Dot(target: target, samples: samples)
        }
    }

    @Test("five dots: the centre and four points inset from the corners, all on screen")
    func fiveDots() {
        let targets = GazeCalibration.dotTargets(in: screen)
        #expect(targets.count == 5)
        #expect(targets.contains(CGPoint(x: screen.midX, y: screen.midY)))
        for target in targets { #expect(screen.insetBy(dx: 20, dy: 20).contains(target)) }
    }

    @Test("a clean linear eye is recovered, with near-zero error at every dot")
    func recoversLinearMap() throws {
        let calibration = try #require(GazeCalibration.fit(dots()))
        let probe = CGPoint(x: 1000, y: 300)
        let mapped = try #require(calibration.screenPoint(for: GazeFeatures(eye: eye(for: probe), head: .zero, confidence: 1)))
        #expect(abs(mapped.point.x - probe.x) < 1 && abs(mapped.point.y - probe.y) < 1)
        #expect(mapped.usedEyes)
        #expect(calibration.dotErrors.count == 5)
        #expect(calibration.dotErrors.allSatisfy { $0.fitError < 1 && $0.heldOutError < 1 })
    }

    @Test("noisy samples give a positive, measured error per dot")
    func noisyFitMeasuresError() throws {
        let calibration = try #require(GazeCalibration.fit(dots(noise: 60)))
        #expect(calibration.meanHeldOutError > 0)
        #expect(calibration.meanHeldOutError < 200)
        #expect(calibration.summary.contains("dot"))
    }

    @Test("with the pupils lost, the head-tilt map from the head-turn pass takes over at lower confidence")
    func headFallback() throws {
        let calibration = try #require(GazeCalibration.fit(dots(), headDots: dots(withEyes: false)))
        let probe = CGPoint(x: 400, y: 700)
        let mapped = try #require(calibration.screenPoint(for: GazeFeatures(eye: nil, head: head(for: probe), confidence: 0.9)))
        #expect(!mapped.usedEyes)
        #expect(abs(mapped.point.x - probe.x) < 1 && abs(mapped.point.y - probe.y) < 1)
        #expect(mapped.confidence < 0.9)
    }

    @Test("a still head (constant yaw and pitch) still calibrates the eyes, with no head fallback")
    func constantHeadStillCalibrates() throws {
        let still = GazeCalibration.dotTargets(in: screen).map { target in
            GazeCalibration.Dot(target: target, samples: (0..<12).map { _ in
                GazeFeatures(eye: eye(for: target), head: CGPoint(x: 0.02, y: -0.01), confidence: 0.9)
            })
        }
        let calibration = try #require(GazeCalibration.fit(still, headDots: still))
        let probe = CGPoint(x: 1000, y: 300)
        let mapped = try #require(calibration.screenPoint(for: GazeFeatures(eye: eye(for: probe), head: .zero, confidence: 1)))
        #expect(abs(mapped.point.x - probe.x) < 1 && abs(mapped.point.y - probe.y) < 1)
        #expect(calibration.screenPoint(for: GazeFeatures(eye: nil, head: .zero, confidence: 1)) == nil,
                "no head map: a lost pupil is no point, not a wrong one")
    }

    @Test("without pupils there is no calibration")
    func noPupilsNoCalibration() {
        #expect(GazeCalibration.fit(dots(withEyes: false)) == nil)
    }

    @Test("fewer than three dots with samples cannot be fitted")
    func tooFewDots() {
        #expect(GazeCalibration.fit(Array(dots().prefix(2))) == nil)
    }

    @Test("a calibration round-trips through JSON, as it is saved per display")
    func codableRoundTrip() throws {
        let calibration = try #require(GazeCalibration.fit(dots(noise: 10)))
        let data = try JSONEncoder().encode(calibration)
        let decoded = try JSONDecoder().decode(GazeCalibration.self, from: data)
        #expect(decoded == calibration)
    }

    @Test("the store keeps one calibration per display")
    func storePerDisplay() throws {
        let defaults = try #require(UserDefaults(suiteName: "GazeCalibrationTests-\(UUID().uuidString)"))
        let store = GazeCalibrationStore(defaults: defaults)
        let calibration = try #require(GazeCalibration.fit(dots()))
        store.save(calibration, display: "display-1")
        #expect(store.load(display: "display-1") == calibration)
        #expect(store.load(display: "display-2") == nil)
    }
}
