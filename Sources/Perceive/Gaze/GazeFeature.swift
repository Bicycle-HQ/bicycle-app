import Base
import CoreGraphics
import Foundation
import Vision

/// Callbacks run on the capture queue. Without a calibration only `onFeatures` fires (the calibration overlay uses it).
public final class GazeFeature: CameraFeature, @unchecked Sendable {

    /// 720p: at 640×480 the pupil landmark is mostly noise.
    public let requirements = CameraRequirements(width: 1280, height: 720, fps: 30)

    private let lock = NSLock()
    private var calibration: GazeCalibration?
    private var filter: GazeFilter
    private var _onFeatures: (@Sendable (GazeFeatures?, TimeInterval) -> Void)?
    private var _onOutput: (@Sendable (GazeFilter.Output) -> Void)?

    public init(screen: CGRect = .zero) {
        filter = GazeFilter(screen: screen)
    }

    public var onFeatures: (@Sendable (GazeFeatures?, TimeInterval) -> Void)? {
        get { lock.withLock { _onFeatures } }
        set { lock.withLock { _onFeatures = newValue } }
    }

    public var onOutput: (@Sendable (GazeFilter.Output) -> Void)? {
        get { lock.withLock { _onOutput } }
        set { lock.withLock { _onOutput = newValue } }
    }

    /// Nil stops `onOutput`.
    public func setCalibration(_ calibration: GazeCalibration?, screen: CGRect) {
        lock.withLock {
            self.calibration = calibration
            filter = GazeFilter(screen: screen)
        }
    }

    // MARK: - CameraFeature

    public func makeRequests() -> [VNRequest] { [GazeEstimator.makeRequest()] }

    public func process(_ frame: CameraFrame, completed requests: [VNRequest]) {
        let faces = requests.compactMap { $0 as? VNDetectFaceLandmarksRequest }.first?.results ?? []
        let features = GazeEstimator.features(from: faces)
        let (featureCallback, outputCallback, output): (
            (@Sendable (GazeFeatures?, TimeInterval) -> Void)?, (@Sendable (GazeFilter.Output) -> Void)?, GazeFilter.Output?
        ) = lock.withLock {
            guard let calibration else { return (_onFeatures, nil, nil) }
            let sample = features
                .flatMap { calibration.screenPoint(for: $0) }
                .map { GazeSample(point: BoardPoint($0.point), confidence: $0.confidence, time: frame.time) }
            return (_onFeatures, _onOutput, filter.update(sample, at: frame.time))
        }
        featureCallback?(features, frame.time)
        if let output { outputCallback?(output) }
    }

    public func start() {}

    public func stop() {
        lock.withLock { filter.reset() }
    }
}
