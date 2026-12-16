import CoreGraphics
import Foundation
import Testing
@testable import Perceive

/// VOI-280. What the gaze asks for: scroll the focused island, pan the
/// canvas, or nothing.
///
/// The rules under test are the guards against an accidental scroll: a
/// ~400 ms dwell, "read into the band, don't jump to it", a slow ramp, an
/// instant stop on look-away, and screen-edge bands that always pan, even
/// over a focused island.
@Suite("Gaze intent")
struct GazeIntentTests {

    /// A 1440 × 900 display, top-left origin.
    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// A focused island well inside the screen: 300...1100 wide, 100...800 tall.
    private let island = CGRect(x: 300, y: 100, width: 800, height: 700)

    private var layout: GazeIntent.Layout { .init(screen: screen, island: island) }

    /// Feeds `points` at 30 Hz from `start`, returning the last action.
    @discardableResult
    private func feed(_ intent: inout GazeIntent, _ points: [CGPoint?], from start: TimeInterval,
                      layout: GazeIntent.Layout? = nil) -> GazeIntent.Action {
        var last = GazeIntent.Action.none
        for (index, point) in points.enumerated() {
            last = intent.update(point, at: start + Double(index) / 30, layout: layout ?? self.layout)
        }
        return last
    }

    /// Holds one point for `duration` at 30 Hz.
    private func hold(_ point: CGPoint?, for duration: TimeInterval) -> [CGPoint?] {
        Array(repeating: point, count: max(1, Int(duration * 30)))
    }

    private var bodyPoint: CGPoint { CGPoint(x: 700, y: 450) }
    /// Just inside the island's bottom band.
    private var bottomBandPoint: CGPoint { CGPoint(x: 700, y: 760) }
    private var topBandPoint: CGPoint { CGPoint(x: 700, y: 130) }

    /// Reading down the island: small steps from the body into the bottom band.
    private var readDown: [CGPoint?] {
        stride(from: 600.0, through: 760.0, by: 20).map { CGPoint(x: 700, y: $0) }
    }

    @Test("gaze resting in the island body does nothing")
    func bodyDoesNothing() {
        var intent = GazeIntent()
        #expect(feed(&intent, hold(bodyPoint, for: 2), from: 0) == .none)
    }

    @Test("reading into the bottom band scrolls down, but only after the dwell")
    func readIntoBottomBandScrolls() {
        var intent = GazeIntent()
        feed(&intent, hold(bodyPoint, for: 0.5), from: 0)
        feed(&intent, readDown, from: 0.5)
        let entered = 0.5 + Double(readDown.count - 1) / 30
        let early = intent.update(bottomBandPoint, at: entered + 0.2, layout: layout)
        #expect(early == .none, "the dwell is ~400 ms")
        let late = intent.update(bottomBandPoint, at: entered + 0.6, layout: layout)
        guard case let .scroll(direction, speed) = late else {
            Issue.record("expected a scroll, got \(late)")
            return
        }
        #expect(direction == .down)
        #expect(speed > 0)
    }

    @Test("reading up into the top band scrolls up")
    func readIntoTopBandScrollsUp() {
        var intent = GazeIntent()
        let readUp = stride(from: 300.0, through: 130.0, by: -20).map { CGPoint(x: 700, y: $0) as CGPoint? }
        feed(&intent, hold(CGPoint(x: 700, y: 300), for: 0.5), from: 0)
        feed(&intent, readUp, from: 0.5)
        let action = feed(&intent, hold(topBandPoint, for: 1), from: 1.0)
        guard case .scroll(.up, _) = action else {
            Issue.record("expected scroll up, got \(action)")
            return
        }
    }

    @Test("jumping into the band from outside the island never scrolls")
    func jumpFromOutsideDoesNotScroll() {
        var intent = GazeIntent()
        feed(&intent, hold(CGPoint(x: 200, y: 450), for: 0.5), from: 0)
        #expect(feed(&intent, hold(bottomBandPoint, for: 2), from: 0.5) == .none)
    }

    @Test("a long jump from the top of the body into the band never scrolls")
    func longJumpDoesNotScroll() {
        var intent = GazeIntent()
        feed(&intent, hold(CGPoint(x: 700, y: 250), for: 0.5), from: 0)
        #expect(feed(&intent, hold(bottomBandPoint, for: 2), from: 0.5) == .none)
    }

    @Test("the scroll ramps up slowly and is capped")
    func scrollRamps() {
        var intent = GazeIntent()
        feed(&intent, hold(bodyPoint, for: 0.5), from: 0)
        feed(&intent, readDown, from: 0.5)
        let entered = 0.5 + Double(readDown.count - 1) / 30
        let tuning = GazeIntent.Tuning()
        func speed(at t: TimeInterval) -> Double {
            if case let .scroll(_, speed) = intent.update(bottomBandPoint, at: t, layout: layout) { return speed }
            return -1
        }
        let first = speed(at: entered + tuning.dwell + 0.05)
        let later = speed(at: entered + tuning.dwell + 0.8)
        let capped = speed(at: entered + tuning.dwell + 10)
        #expect(first > 0 && first < later, "first \(first), later \(later)")
        #expect(capped <= tuning.maxScrollSpeed + 0.001)
        #expect(capped > later)
    }

    @Test("looking away stops at once, and coming straight back into the band does not resume")
    func lookAwayStops() {
        var intent = GazeIntent()
        feed(&intent, hold(bodyPoint, for: 0.5), from: 0)
        feed(&intent, readDown, from: 0.5)
        let scrolling = feed(&intent, hold(bottomBandPoint, for: 1), from: 1.0)
        guard case .scroll = scrolling else {
            Issue.record("precondition: expected a scroll, got \(scrolling)")
            return
        }
        #expect(intent.update(nil, at: 2.05, layout: layout) == .none)
        #expect(feed(&intent, hold(bottomBandPoint, for: 2), from: 2.1) == .none,
                "returning into the band is a jump, not reading")
    }

    @Test("small jitter just outside the band keeps an active scroll going")
    func hysteresisKeepsScroll() {
        var intent = GazeIntent()
        feed(&intent, hold(bodyPoint, for: 0.5), from: 0)
        feed(&intent, readDown, from: 0.5)
        feed(&intent, hold(bottomBandPoint, for: 1), from: 1.0)
        let band = GazeIntent.Tuning().islandBand(for: island)
        let jitter = CGPoint(x: 700, y: island.maxY - band - 8)
        let action = intent.update(jitter, at: 2.05, layout: layout)
        guard case .scroll(.down, _) = action else {
            Issue.record("expected the scroll to continue, got \(action)")
            return
        }
    }

    @Test("the right screen edge pans right after the dwell")
    func rightEdgePans() {
        var intent = GazeIntent()
        let edge = CGPoint(x: 1435, y: 450)
        #expect(intent.update(edge, at: 0, layout: .init(screen: screen, island: nil)) == .none)
        let action = feed(&intent, hold(edge, for: 1), from: 0.05, layout: .init(screen: screen, island: nil))
        guard case let .pan(dx, dy, speed) = action else {
            Issue.record("expected a pan, got \(action)")
            return
        }
        #expect(dx == 1 && dy == 0)
        #expect(speed > 0)
    }

    @Test("a screen edge pans even when the focused island covers it")
    func edgeBeatsIsland() {
        var intent = GazeIntent()
        let wide = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let edge = CGPoint(x: 700, y: 896)
        let action = feed(&intent, hold(edge, for: 1), from: 0, layout: .init(screen: screen, island: wide))
        guard case let .pan(dx, dy, _) = action else {
            Issue.record("expected a pan, got \(action)")
            return
        }
        #expect(dx == 0 && dy == 1)
    }

    @Test("a corner pans diagonally")
    func cornerPansDiagonally() {
        var intent = GazeIntent()
        let action = feed(&intent, hold(CGPoint(x: 4, y: 4), for: 1), from: 0)
        guard case let .pan(dx, dy, _) = action else {
            Issue.record("expected a pan, got \(action)")
            return
        }
        #expect(dx == -1 && dy == -1)
    }

    @Test("with no island focused, the island bands do nothing")
    func noIslandNoScroll() {
        var intent = GazeIntent()
        let noIsland = GazeIntent.Layout(screen: screen, island: nil)
        feed(&intent, hold(bodyPoint, for: 0.5), from: 0, layout: noIsland)
        feed(&intent, readDown, from: 0.5, layout: noIsland)
        #expect(feed(&intent, hold(bottomBandPoint, for: 2), from: 1.0, layout: noIsland) == .none)
    }
}
