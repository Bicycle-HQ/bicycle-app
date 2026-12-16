import CoreImage
import CoreVideo
import Foundation
import ImageIO

public struct CameraRequirements: Sendable, Equatable {
    public var width: Int
    public var height: Int
    public var fps: Double

    public init(width: Int, height: Int, fps: Double) {
        self.width = width
        self.height = height
        self.fps = fps
    }

    /// Nil for no requests. A subscriber that asked for less is thinned, never given a second session.
    public static func combined(_ all: [CameraRequirements]) -> CameraRequirements? {
        guard let first = all.first else { return nil }
        return all.dropFirst().reduce(first) { result, next in
            CameraRequirements(width: max(result.width, next.width),
                               height: max(result.height, next.height),
                               fps: max(result.fps, next.fps))
        }
    }
}

/// `time` is `ProcessInfo.systemUptime`, the clock gaze and the hotkey use. Unchecked because `CVPixelBuffer` is not Sendable; read-only after capture.
public struct CameraFrame: @unchecked Sendable {
    public let pixelBuffer: CVPixelBuffer
    public let time: TimeInterval

    public init(pixelBuffer: CVPixelBuffer, time: TimeInterval) {
        self.pixelBuffer = pixelBuffer
        self.time = time
    }
}

public enum CameraStatus: Sendable, Equatable {
    case off
    case running
    /// Subscribers are waiting, but the Mac is asleep or locked.
    case paused
    case inUseByAnotherApp
    case denied
    case unavailable(String)
}

/// Each reason clears only on its own end, so a dark wake or a wake while locked keeps the camera off.
public enum CameraPauseReason: Sendable, Hashable {
    case systemSleep
    case displaySleep
    case screenLocked
}

public protocol CameraCapture: AnyObject, Sendable {
    func setHandlers(onFrame: @escaping @Sendable (CameraFrame) -> Void,
                     onStatus: @escaping @Sendable (CameraStatus) -> Void)
    func run(_ requirements: CameraRequirements)
    func stop()
}

public struct CameraSubscription: Hashable, Sendable {
    fileprivate let id: UUID
}

/// The one owner of the camera: ref-counted subscribers, runs at the highest request, drops late
/// frames. Frames never leave the Mac.
public final class CameraSource: @unchecked Sendable {

    private struct Subscriber {
        let requirements: CameraRequirements
        let handler: @Sendable (CameraFrame) -> Void
        var lastDelivered: TimeInterval?
    }

    private let capture: any CameraCapture
    private let lock = NSLock()
    /// Separate from `lock` so a capture that reports status synchronously from `run` cannot deadlock.
    private let configLock = NSLock()

    private var subscribers: [UUID: Subscriber] = [:]
    private var pauseReasons: Set<CameraPauseReason> = []
    private var running: CameraRequirements?
    private var lastFrameTime: TimeInterval?
    private var delivering = false
    private var latestFrame: CameraFrame?
    private var _status: CameraStatus = .off
    private var _onStatusChange: (@Sendable (CameraStatus) -> Void)?

    public init(capture: any CameraCapture) {
        self.capture = capture
        capture.setHandlers(
            onFrame: { [weak self] frame in self?.deliver(frame) },
            onStatus: { [weak self] status in self?.captureReported(status) }
        )
    }

    // MARK: - State

    public var status: CameraStatus { lock.withLock { _status } }

    /// Called on whatever thread the change happened on.
    public var onStatusChange: (@Sendable (CameraStatus) -> Void)? {
        get { lock.withLock { _onStatusChange } }
        set { lock.withLock { _onStatusChange = newValue } }
    }

    public var isRunning: Bool { lock.withLock { running != nil } }
    public var subscriberCount: Int { lock.withLock { subscribers.count } }

    // MARK: - Subscribers

    /// `handler` runs on the capture queue and must return quickly or later frames are dropped.
    public func subscribe(_ requirements: CameraRequirements,
                          handler: @escaping @Sendable (CameraFrame) -> Void) -> CameraSubscription {
        let id = UUID()
        lock.withLock { subscribers[id] = Subscriber(requirements: requirements, handler: handler) }
        reconcile()
        return CameraSubscription(id: id)
    }

    /// Harmless to call twice.
    public func unsubscribe(_ subscription: CameraSubscription) {
        let removed = lock.withLock { subscribers.removeValue(forKey: subscription.id) != nil }
        guard removed else { return }
        reconcile()
    }

    // MARK: - Sleep and lock

    public func pause(_ reason: CameraPauseReason) {
        let changed = lock.withLock { pauseReasons.insert(reason).inserted }
        guard changed else { return }
        reconcile()
    }

    public func resume(_ reason: CameraPauseReason) {
        let changed = lock.withLock { pauseReasons.remove(reason) != nil }
        guard changed else { return }
        reconcile()
    }

    // MARK: - Snapshot

    /// Not wired to anything yet.
    public func snapshot(quality: Double = 0.8) -> Data? {
        let frame: CameraFrame? = lock.withLock { running == nil ? nil : latestFrame }
        guard let frame else { return nil }
        let image = CIImage(cvPixelBuffer: frame.pixelBuffer)
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        return CIContext().jpegRepresentation(of: image, colorSpace: space, options: [key: quality])
    }

    // MARK: - Internals

    private func reconcile() {
        configLock.lock()
        defer { configLock.unlock() }
        let (desired, changed): (CameraRequirements?, Bool) = lock.withLock {
            let desired = pauseReasons.isEmpty
                ? CameraRequirements.combined(subscribers.values.map(\.requirements))
                : nil
            let changed = desired != running
            running = desired
            if desired == nil {
                lastFrameTime = nil
                latestFrame = nil
            }
            return (desired, changed)
        }
        if changed {
            if let desired { capture.run(desired) } else { capture.stop() }
        }
        let next: CameraStatus = lock.withLock {
            if running != nil {
                // Keep a reported problem until the capture says otherwise; only a stopped camera clears it.
                if case .running = _status { return .running }
                if case .off = _status { return .running }
                if case .paused = _status { return .running }
                return _status
            }
            return pauseReasons.isEmpty || subscribers.isEmpty ? .off : .paused
        }
        setStatus(next)
    }

    private func captureReported(_ status: CameraStatus) {
        // A report from a camera this source already stopped is stale.
        guard isRunning || status != .running else { return }
        setStatus(status)
    }

    private func setStatus(_ status: CameraStatus) {
        let callback: (@Sendable (CameraStatus) -> Void)? = lock.withLock {
            guard _status != status else { return nil }
            _status = status
            return _onStatusChange
        }
        callback?(status)
    }

    private func deliver(_ frame: CameraFrame) {
        let due: [(@Sendable (CameraFrame) -> Void)] = lock.withLock {
            guard running != nil, pauseReasons.isEmpty, !delivering else { return [] }
            if let last = lastFrameTime, frame.time <= last { return [] }
            lastFrameTime = frame.time
            latestFrame = frame
            var handlers: [(@Sendable (CameraFrame) -> Void)] = []
            for (id, subscriber) in subscribers {
                let interval = 1 / max(subscriber.requirements.fps, 0.1)
                // Quarter-interval slack so 10 fps on a 30 fps stream takes every third frame when times wobble.
                if let last = subscriber.lastDelivered, frame.time - last < interval * 0.75 { continue }
                subscribers[id]?.lastDelivered = frame.time
                handlers.append(subscriber.handler)
            }
            if !handlers.isEmpty { delivering = true }
            return handlers
        }
        guard !due.isEmpty else { return }
        for handler in due { handler(frame) }
        lock.withLock { delivering = false }
    }
}
