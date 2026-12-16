import Base
import CoreGraphics
import Foundation
import Testing
@testable import Perceive

/// VOI-280. The One Euro filter that takes the jitter out of a webcam gaze,
/// and the face-away / off-screen detection that stops everything.
@Suite("Gaze filter")
struct GazeFilterTests {

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    private func sample(_ x: CGFloat, _ y: CGFloat, at time: TimeInterval, confidence: Double = 0.9) -> GazeSample {
        GazeSample(point: BoardPoint(x: x, y: y), confidence: confidence, time: time)
    }

    @Test("the One Euro filter shrinks jitter on a still target")
    func oneEuroShrinksJitter() {
        var filter = OneEuroFilter(minCutoff: 1.0, beta: 0.0)
        var raw: [Double] = []
        var smooth: [Double] = []
        for index in 0..<120 {
            let value = 500 + (index.isMultiple(of: 2) ? 40.0 : -40.0)
            raw.append(value)
            smooth.append(filter.filter(value, at: Double(index) / 30))
        }
        func spread(_ values: ArraySlice<Double>) -> Double { (values.max() ?? 0) - (values.min() ?? 0) }
        #expect(spread(smooth[60...]) < spread(raw[60...]) / 3)
    }

    @Test("the One Euro filter follows a real move")
    func oneEuroFollowsAMove() {
        var filter = OneEuroFilter(minCutoff: 1.0, beta: 0.05)
        var last = 0.0
        for index in 0..<30 { last = filter.filter(100, at: Double(index) / 30) }
        for index in 30..<60 { last = filter.filter(900, at: Double(index) / 30) }
        #expect(abs(last - 900) < 20, "after a second at the new place the output is \(last)")
    }

    @Test("a lost face is away, at once")
    func lostFaceIsAway() {
        var filter = GazeFilter(screen: screen)
        _ = filter.update(sample(700, 450, at: 0), at: 0)
        #expect(filter.update(nil, at: 0.033) == .away)
    }

    @Test("a low-confidence sample is away")
    func lowConfidenceIsAway() {
        var filter = GazeFilter(screen: screen)
        #expect(filter.update(sample(700, 450, at: 0, confidence: 0.05), at: 0) == .away)
    }

    @Test("a gaze well past the screen edge is off screen")
    func pastTheEdgeIsOffScreen() {
        var filter = GazeFilter(screen: screen)
        #expect(filter.update(sample(1700, 450, at: 0), at: 0) == .offScreen)
        #expect(filter.update(sample(700, -300, at: 0.03), at: 0.03) == .offScreen)
    }

    @Test("a gaze more than 40 pt past the edge is off screen, not an edge hit")
    func wellPastTheEdgeIsOffScreen() {
        var filter = GazeFilter(screen: screen)
        #expect(filter.update(sample(1500, 450, at: 0), at: 0) == .offScreen)
        #expect(filter.update(sample(700, 960, at: 0.03), at: 0.03) == .offScreen)
    }

    @Test("a gaze slightly past the edge is clamped onto the screen")
    func slightlyPastIsClamped() {
        var filter = GazeFilter(screen: screen)
        guard case let .gaze(output) = filter.update(sample(1450, 450, at: 0), at: 0) else {
            Issue.record("expected a gaze")
            return
        }
        #expect(output.point.x <= screen.maxX)
    }

    @Test("after looking away, the first sample back is taken as it is")
    func resetsAfterAway() {
        var filter = GazeFilter(screen: screen)
        for index in 0..<30 { _ = filter.update(sample(200, 200, at: Double(index) / 30), at: Double(index) / 30) }
        _ = filter.update(nil, at: 1.1)
        guard case let .gaze(output) = filter.update(sample(1200, 700, at: 1.2), at: 1.2) else {
            Issue.record("expected a gaze")
            return
        }
        #expect(abs(output.point.x - 1200) < 0.5 && abs(output.point.y - 700) < 0.5,
                "no smoothing across a look-away; got \(output.point)")
    }
}
