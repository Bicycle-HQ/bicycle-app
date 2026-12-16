import CoreVideo
import Foundation
import Testing
@testable import Perceive

/// VOI-280. The one shared camera: reference-counted subscribers, each at
/// its own resolution and rate, late frames dropped, paused on sleep or
/// lock, and "another app has the camera" reported.
@Suite("Camera source")
struct CameraSourceTests {

    /// Records what the source asked of the camera, and lets a test push
    /// frames as if the camera produced them.
    final class FakeCapture: CameraCapture, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        var calls: [String] { lock.withLock { _calls } }
        private(set) var running: CameraRequirements?
        private var onFrame: (@Sendable (CameraFrame) -> Void)?
        private var onStatus: (@Sendable (CameraStatus) -> Void)?

        func setHandlers(onFrame: @escaping @Sendable (CameraFrame) -> Void,
                         onStatus: @escaping @Sendable (CameraStatus) -> Void) {
            self.onFrame = onFrame
            self.onStatus = onStatus
        }
        func run(_ requirements: CameraRequirements) {
            lock.withLock { _calls.append("run \(requirements.width)x\(requirements.height)@\(Int(requirements.fps))") }
            running = requirements
        }
        func stop() {
            lock.withLock { _calls.append("stop") }
            running = nil
        }
        func push(at time: TimeInterval) { onFrame?(CameraFrame(pixelBuffer: Self.buffer, time: time)) }
        func report(_ status: CameraStatus) { onStatus?(status) }

        nonisolated(unsafe) static let buffer: CVPixelBuffer = {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(kCFAllocatorDefault, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer)
            return buffer!
        }()
    }

    /// Counts frames delivered to one subscriber.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var _times: [TimeInterval] = []
        var times: [TimeInterval] { lock.withLock { _times } }
        func add(_ frame: CameraFrame) { lock.withLock { _times.append(frame.time) } }
    }

    private let low = CameraRequirements(width: 640, height: 480, fps: 10)
    private let high = CameraRequirements(width: 1280, height: 720, fps: 30)

    @Test("the first subscriber starts the camera; the last one leaving stops it")
    func refCounting() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        #expect(!source.isRunning)
        let a = source.subscribe(low) { _ in }
        #expect(source.isRunning)
        #expect(source.subscriberCount == 1)
        let b = source.subscribe(low) { _ in }
        #expect(source.subscriberCount == 2)
        source.unsubscribe(a)
        #expect(source.isRunning, "one subscriber is still there")
        source.unsubscribe(b)
        #expect(!source.isRunning)
        #expect(capture.calls == ["run 640x480@10", "stop"])
    }

    @Test("the camera runs at the highest request, and drops back when that subscriber leaves")
    func highestRequestWins() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        _ = source.subscribe(low) { _ in }
        let b = source.subscribe(high) { _ in }
        #expect(capture.running == high)
        source.unsubscribe(b)
        #expect(capture.running == low)
        #expect(capture.calls == ["run 640x480@10", "run 1280x720@30", "run 640x480@10"])
    }

    @Test("unsubscribing twice is harmless")
    func doubleUnsubscribe() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let a = source.subscribe(low) { _ in }
        source.unsubscribe(a)
        source.unsubscribe(a)
        #expect(capture.calls == ["run 640x480@10", "stop"])
    }

    @Test("each subscriber gets frames at its own rate")
    func perSubscriberRate() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let slow = Counter()
        let fast = Counter()
        _ = source.subscribe(low) { slow.add($0) }
        _ = source.subscribe(high) { fast.add($0) }
        for index in 0..<30 { capture.push(at: 100 + Double(index) / 30) }
        #expect(fast.times.count == 30)
        #expect((9...11).contains(slow.times.count), "10 fps of a 30 fps stream, got \(slow.times.count)")
    }

    @Test("a frame older than the last one delivered is dropped")
    func lateFrameDropped() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let counter = Counter()
        _ = source.subscribe(high) { counter.add($0) }
        capture.push(at: 10.0)
        capture.push(at: 9.9)
        #expect(counter.times == [10.0])
    }

    @Test("a frame arriving while the last one is still being handled is dropped, never queued")
    func busyFrameDropped() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let counter = Counter()
        _ = source.subscribe(high) { frame in
            counter.add(frame)
            // The camera produces the next frame before this handler returns.
            if frame.time == 10.0 { capture.push(at: 10.034) }
        }
        capture.push(at: 10.0)
        #expect(counter.times == [10.0])
    }

    @Test("pausing stops the camera and delivers nothing; resuming restarts it")
    func pauseAndResume() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let counter = Counter()
        _ = source.subscribe(high) { counter.add($0) }
        source.pause(.systemSleep)
        #expect(!source.isRunning)
        #expect(source.status == .paused)
        capture.push(at: 1.0)
        #expect(counter.times.isEmpty)
        source.pause(.screenLocked)
        source.resume(.systemSleep)
        #expect(!source.isRunning, "still locked")
        source.resume(.screenLocked)
        #expect(source.isRunning)
        #expect(capture.calls == ["run 1280x720@30", "stop", "run 1280x720@30"])
    }

    @Test("system wake does not clear a display sleep: a dark wake keeps the camera off")
    func darkWakeKeepsCameraOff() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        _ = source.subscribe(low) { _ in }
        source.pause(.systemSleep)
        source.pause(.displaySleep)
        source.resume(.systemSleep)
        #expect(!source.isRunning, "the displays are still asleep")
        source.resume(.displaySleep)
        #expect(source.isRunning)
    }

    @Test("a subscriber arriving while paused does not start the camera")
    func subscribeWhilePaused() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        source.pause(.systemSleep)
        _ = source.subscribe(low) { _ in }
        #expect(!source.isRunning)
        source.resume(.systemSleep)
        #expect(source.isRunning)
    }

    @Test("the camera being held by another app is reported")
    func inUseReported() {
        let capture = FakeCapture()
        let source = CameraSource(capture: capture)
        let seen = Counter()
        source.onStatusChange = { status in if status == .inUseByAnotherApp { seen.add(CameraFrame(pixelBuffer: FakeCapture.buffer, time: 1)) } }
        _ = source.subscribe(low) { _ in }
        capture.report(.inUseByAnotherApp)
        #expect(source.status == .inUseByAnotherApp)
        #expect(seen.times.count == 1)
    }

    @Test("combined requirements take the largest of each")
    func combined() {
        let mixed = CameraRequirements.combined([
            CameraRequirements(width: 1280, height: 720, fps: 10),
            CameraRequirements(width: 640, height: 480, fps: 30),
        ])
        #expect(mixed == CameraRequirements(width: 1280, height: 720, fps: 30))
        #expect(CameraRequirements.combined([]) == nil)
    }
}
