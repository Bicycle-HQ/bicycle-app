import Foundation
import Testing
@testable import Base
@testable import Stage

private actor PausedLaserCapture: CanvasCapturing {
    private var pendingCapture: CheckedContinuation<Data?, Never>?

    func capture() async -> Data? {
        await withCheckedContinuation { continuation in
            pendingCapture = continuation
        }
    }

    func isPending() -> Bool { pendingCapture != nil }

    func finish(with image: Data?) {
        let pending = pendingCapture
        pendingCapture = nil
        pending?.resume(returning: image)
    }
}

struct LaserSessionTests {
    @Test("turning off during capture keeps marks until the screenshot is saved")
    @MainActor
    func turningOffDuringCapture() async {
        let capturer = PausedLaserCapture()
        let laser = LaserSession(capturer: capturer)
        let markedImage = Data("marked screenshot".utf8)

        laser.setOn(true)
        laser.strokeEnded(LaserStroke(points: [BoardPoint(x: 12, y: 24)]))
        let startDeadline = Date().addingTimeInterval(2)
        while !(await capturer.isPending()), Date() < startDeadline { await Task.yield() }
        #expect(await capturer.isPending())
        laser.setOn(false)

        #expect(!laser.isOn)
        #expect(laser.strokes.count == 1)
        #expect(laser.screenshot == nil)

        await capturer.finish(with: markedImage)
        let finishDeadline = Date().addingTimeInterval(2)
        while laser.screenshot != markedImage, Date() < finishDeadline { await Task.yield() }
        #expect(laser.screenshot == markedImage)
        #expect(laser.strokes.isEmpty)
        #expect(laser.marks?.imagePNG == markedImage)
    }

    @Test("each stroke is resolved at its end, and after undo the resolution follows the strokes left")
    @MainActor
    func resolutionFollowsUndo() async {
        let laser = LaserSession(capturer: NoCanvasCapture())
        laser.resolver = { stroke in
            let id = (stroke.points.first?.x ?? 0) < 100 ? "A" : "B"
            return LaserStrokeResult(hits: [LaserTarget(id: id, label: id, how: .touched)])
        }
        laser.setOn(true)
        laser.strokeEnded(LaserStroke(points: [BoardPoint(x: 10, y: 10)]))
        #expect(laser.resolution?.targets.map(\.id) == ["A"])
        laser.strokeEnded(LaserStroke(points: [BoardPoint(x: 200, y: 10)]))
        #expect(laser.marks?.resolution?.targets.map(\.id) == ["A", "B"])
        laser.undoLastStroke()
        #expect(laser.resolution?.targets.map(\.id) == ["A"])
        laser.undoLastStroke()
        #expect(laser.resolution == nil)
        laser.strokeEnded(LaserStroke(points: [BoardPoint(x: 10, y: 10)]))
        laser.clear(reason: "test")
        #expect(laser.resolution == nil)
    }

    @Test("each stroke is resolved once against the board at its end; undo does not re-resolve")
    @MainActor
    func strokeResultsAreCached() {
        let laser = LaserSession(capturer: NoCanvasCapture())
        var aX: Double = 0, bX: Double = 200
        var calls = 0
        laser.resolver = { stroke in
            calls += 1
            let a = LaserCandidate(id: "A", label: "A", frame: BoardRect(x: aX, y: 0, width: 100, height: 50))
            let b = LaserCandidate(id: "B", label: "B", frame: BoardRect(x: bX, y: 0, width: 100, height: 50))
            return LaserTargets.resolveStroke(stroke, candidates: [a, b])
        }
        laser.setOn(true)
        laser.strokeEnded(LaserTargetsTests.loop(around: BoardRect(x: 0, y: 0, width: 100, height: 50)))
        aX = 600; bX = 400
        laser.strokeEnded(LaserTargetsTests.loop(around: BoardRect(x: 400, y: 0, width: 100, height: 50)))
        #expect(laser.resolution?.targets.map(\.id) == ["A", "B"])
        #expect(laser.resolution?.confident == true)
        #expect(calls == 2)
        laser.undoLastStroke()
        #expect(laser.resolution?.targets.map(\.id) == ["A"])
        #expect(calls == 2)
    }
}
