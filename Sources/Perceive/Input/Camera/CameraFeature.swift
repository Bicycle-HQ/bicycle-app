import Foundation
import Vision

/// Features hand their requests to `CameraFeatureRunner`, which runs one Vision pass per frame for all of them.
public protocol CameraFeature: AnyObject, Sendable {
    var requirements: CameraRequirements { get }
    /// Called on the capture queue.
    func makeRequests() -> [VNRequest]
    /// Called on the capture queue, right after the Vision pass.
    func process(_ frame: CameraFrame, completed requests: [VNRequest])
    func start()
    func stop()
}

/// The subscription asks for the largest of the features' requirements.
public final class CameraFeatureRunner: @unchecked Sendable {
    private let source: CameraSource
    private let lock = NSLock()
    /// Held across a whole add or remove so interleaved changes cannot leak a subscription and keep the camera on.
    private let changeLock = NSLock()
    private var features: [any CameraFeature] = []
    private var subscription: CameraSubscription?

    public init(source: CameraSource) {
        self.source = source
    }

    public var isEmpty: Bool { lock.withLock { features.isEmpty } }

    public func add(_ feature: any CameraFeature) {
        changeLock.lock()
        defer { changeLock.unlock() }
        let added = lock.withLock { () -> Bool in
            guard !features.contains(where: { $0 === feature }) else { return false }
            features.append(feature)
            return true
        }
        guard added else { return }
        feature.start()
        resubscribe()
    }

    public func remove(_ feature: any CameraFeature) {
        changeLock.lock()
        defer { changeLock.unlock() }
        let removed = lock.withLock { () -> Bool in
            let before = features.count
            features.removeAll { $0 === feature }
            return features.count != before
        }
        guard removed else { return }
        feature.stop()
        resubscribe()
    }

    /// Subscribes before dropping the old subscription so a change never turns the camera off and on.
    private func resubscribe() {
        let (requirements, old) = lock.withLock {
            (CameraRequirements.combined(features.map(\.requirements)), subscription)
        }
        var next: CameraSubscription?
        if let requirements {
            next = source.subscribe(requirements) { [weak self] frame in self?.handle(frame) }
        }
        lock.withLock { subscription = next }
        if let old { source.unsubscribe(old) }
    }

    private func handle(_ frame: CameraFrame) {
        let current = lock.withLock { features }
        guard !current.isEmpty else { return }
        let perFeature = current.map { ($0, $0.makeRequests()) }
        let all = perFeature.flatMap(\.1)
        guard !all.isEmpty else { return }
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixelBuffer, orientation: .up, options: [:])
        do {
            try handler.perform(all)
        } catch {
            return
        }
        for (feature, requests) in perFeature { feature.process(frame, completed: requests) }
    }
}
