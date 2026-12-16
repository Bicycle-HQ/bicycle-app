import Foundation

/// Where the person is looking on one display. Drives the UI directly, never the voice model.
/// `point` is in display points, top-left origin (the calibration space); `confidence` is 0...1.
public struct GazeSample: Sendable, Equatable {
    public var point: BoardPoint
    public var confidence: Double
    /// Seconds, monotonic (`ProcessInfo.systemUptime`).
    public var time: TimeInterval

    public init(point: BoardPoint, confidence: Double, time: TimeInterval) {
        self.point = point
        self.confidence = confidence
        self.time = time
    }
}

/// A discrete thing the camera saw, for the voice model. Nothing produces or reads one yet.
public struct CameraObservation: Sendable, Equatable {
    /// Free text, e.g. "rep" or "form".
    public var kind: String
    public var payload: [String: String]
    public var time: TimeInterval

    public init(kind: String, payload: [String: String] = [:], time: TimeInterval) {
        self.kind = kind
        self.payload = payload
        self.time = time
    }
}
