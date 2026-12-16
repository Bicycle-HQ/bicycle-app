import Base
import Foundation
import Testing
@testable import Stage

// VOI-28, the generative-UI ticket, task 4: `IslandPlacer` places new
// islands beside their parent (or beside whatever else is occupied), the
// same input-only contract `LayoutEngine` holds for nodes.

@Suite("IslandPlacer")
struct IslandPlacerTests {
    let size = BoardSize(width: 560, height: 420)

    @Test("a child lands to the right of its parent at the same top")
    func rightOfParent() {
        let parent = BoardRect(x: 40, y: 40, width: 720, height: 480)
        let frame = IslandPlacer.place(size: size, parent: parent, occupied: [parent])
        #expect(frame == BoardRect(x: 40 + 720 + IslandPlacer.gap, y: 40, width: 560, height: 420))
    }

    @Test("an occupied slot pushes the child down by height plus gap until it is clear")
    func stepsDown() {
        let parent = BoardRect(x: 40, y: 40, width: 720, height: 480)
        let taken = BoardRect(x: 820, y: 40, width: 560, height: 420)
        let frame = IslandPlacer.place(size: size, parent: parent, occupied: [parent, taken])
        #expect(frame.origin == BoardPoint(x: 820, y: 40 + 420 + IslandPlacer.gap))
        #expect(!frame.intersects(taken.insetBy(dx: 1, dy: 1)))
    }

    @Test("no parent: right of the rightmost occupied frame; empty canvas: the origin")
    func noParent() {
        #expect(IslandPlacer.place(size: size, parent: nil, occupied: []) == BoardRect(origin: IslandPlacer.origin, size: size))
        let a = BoardRect(x: 40, y: 40, width: 720, height: 480), b = BoardRect(x: 780, y: 40, width: 300, height: 220)
        let frame = IslandPlacer.place(size: size, parent: nil, occupied: [a, b])
        #expect(frame.origin == BoardPoint(x: 1080 + IslandPlacer.gap, y: IslandPlacer.origin.y))
    }

    @Test("placed frames are input only — the result never overlaps any of them")
    func neverOverlaps() {
        var occupied: [BoardRect] = [BoardRect(x: 40, y: 40, width: 720, height: 480)]
        for _ in 0..<12 {
            let f = IslandPlacer.place(size: size, parent: occupied[0], occupied: occupied)
            for o in occupied { #expect(!f.intersects(o.insetBy(dx: 1, dy: 1))) }
            occupied.append(f)
        }
    }

    @Test("prepend on an empty board: the new island goes at the origin and nothing moves")
    func prependEmptyBoard() {
        let result = IslandPlacer.prepend(size: size, row: [:], fixed: [])
        #expect(result.frame == BoardRect(origin: IslandPlacer.origin, size: size))
        #expect(result.moved.isEmpty)
    }

    @Test("prepend puts the new island first and shifts the row right, keeping its order")
    func prependShiftsRow() {
        let a = BoardRect(x: 40, y: 40, width: 560, height: 420)
        let b = BoardRect(x: 660, y: 40, width: 560, height: 420)
        let result = IslandPlacer.prepend(size: size, row: ["a": a, "b": b], fixed: [])
        #expect(result.frame == BoardRect(origin: IslandPlacer.origin, size: size))
        let shift = size.width + IslandPlacer.gap
        #expect(result.moved["a"] == a.offsetBy(dx: shift, dy: 0))
        #expect(result.moved["b"] == b.offsetBy(dx: shift, dy: 0))
    }

    @Test("prepend never moves a fixed island, such as one dragged off the row")
    func prependLeavesFixedAlone() {
        let a = BoardRect(x: 40, y: 40, width: 560, height: 420)
        let dragged = BoardRect(x: 40, y: 520, width: 560, height: 420)
        let result = IslandPlacer.prepend(size: size, row: ["a": a], fixed: [dragged])
        #expect(Set(result.moved.keys) == ["a"])
        #expect(result.moved["a"] == a.offsetBy(dx: size.width + IslandPlacer.gap, dy: 0))
    }

    @Test("prepend pushes a shifted island past a fixed one, and the islands after it follow")
    func prependPushesPastFixed() {
        let a = BoardRect(x: 40, y: 40, width: 560, height: 420)
        let b = BoardRect(x: 660, y: 40, width: 560, height: 420)
        let blocker = BoardRect(x: 660, y: 40, width: 300, height: 220)
        let result = IslandPlacer.prepend(size: size, row: ["a": a, "b": b], fixed: [blocker])
        #expect(result.moved["a"] == BoardRect(x: blocker.maxX + IslandPlacer.gap, y: 40, width: 560, height: 420))
        #expect(result.moved["b"] == BoardRect(x: blocker.maxX + IslandPlacer.gap + 560 + IslandPlacer.gap,
                                             y: 40, width: 560, height: 420))
        for frame in result.moved.values {
            #expect(!frame.intersects(blocker.insetBy(dx: 1, dy: 1)))
        }
    }

    @Test("a column dense enough to trip the step-down guard still returns a frame that overlaps nothing")
    func denseColumnTripsGuardButNeverOverlaps() {
        let parent = BoardRect(x: 40, y: 40, width: 720, height: 480)
        // Block every y the step-down loop would try — including the one
        // spot just past where the 200-iteration guard trips — so the loop
        // is guaranteed to exhaust its guard still intersecting something,
        // forcing the no-parent fallback.
        let startX = parent.maxX + IslandPlacer.gap
        var occupied: [BoardRect] = [parent]
        for i in 0..<205 {
            let y = parent.minY + Double(i) * (size.height + IslandPlacer.gap)
            occupied.append(BoardRect(x: startX, y: y, width: size.width, height: size.height))
        }

        let frame = IslandPlacer.place(size: size, parent: parent, occupied: occupied)
        for o in occupied { #expect(!frame.intersects(o.insetBy(dx: 1, dy: 1))) }
    }
}
