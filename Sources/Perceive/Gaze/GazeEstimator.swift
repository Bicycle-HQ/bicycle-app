import CoreGraphics
import Foundation
import Vision

/// `eye` is in eye widths (nil when no pupil is usable); `head` is yaw/pitch in radians. The calibration absorbs signs and mirroring.
public struct GazeFeatures: Codable, Equatable, Sendable {
    public var eye: CGPoint?
    public var head: CGPoint
    public var confidence: Double

    public init(eye: CGPoint?, head: CGPoint, confidence: Double) {
        self.eye = eye
        self.head = head
        self.confidence = confidence
    }
}

/// Webcam pupils are a few pixels: good for screen regions, not for following a line of text.
public enum GazeEstimator {

    /// Revision 3 is the one that reports pupils.
    public static func makeRequest() -> VNDetectFaceLandmarksRequest {
        let request = VNDetectFaceLandmarksRequest()
        request.revision = VNDetectFaceLandmarksRequestRevision3
        return request
    }

    static let minimumLandmarkConfidence: Float = 0.5
    /// Height / width; flatter is a blink.
    static let minimumEyeOpenness: CGFloat = 0.12

    public static func features(from faces: [VNFaceObservation]) -> GazeFeatures? {
        guard let face = faces.max(by: { area($0.boundingBox) < area($1.boundingBox) }) else { return nil }
        let head = CGPoint(x: face.yaw?.doubleValue ?? 0, y: face.pitch?.doubleValue ?? 0)
        var confidence = Double(face.confidence)
        var eye: CGPoint?
        if let landmarks = face.landmarks {
            confidence *= Double(landmarks.confidence)
            if landmarks.confidence >= minimumLandmarkConfidence {
                let offsets = [
                    offset(pupil: landmarks.leftPupil, outline: landmarks.leftEye),
                    offset(pupil: landmarks.rightPupil, outline: landmarks.rightEye),
                ].compactMap { $0 }
                if !offsets.isEmpty {
                    let count = CGFloat(offsets.count)
                    eye = CGPoint(x: offsets.map(\.x).reduce(0, +) / count,
                                  y: offsets.map(\.y).reduce(0, +) / count)
                }
            }
        }
        return GazeFeatures(eye: eye, head: head, confidence: confidence)
    }

    /// In eye widths.
    static func offset(pupil: VNFaceLandmarkRegion2D?, outline: VNFaceLandmarkRegion2D?) -> CGPoint? {
        guard let pupil, pupil.pointCount > 0, let outline, outline.pointCount >= 4 else { return nil }
        return offset(pupil: pupil.normalizedPoints[0], outline: outline.normalizedPoints)
    }

    static func offset(pupil: CGPoint, outline: [CGPoint]) -> CGPoint? {
        guard let minX = outline.map(\.x).min(), let maxX = outline.map(\.x).max(),
              let minY = outline.map(\.y).min(), let maxY = outline.map(\.y).max() else { return nil }
        let width = maxX - minX
        guard width > 0, (maxY - minY) / width >= minimumEyeOpenness else { return nil }
        let centre = CGPoint(x: (minX + maxX) / 2, y: (minY + maxY) / 2)
        return CGPoint(x: (pupil.x - centre.x) / width, y: (pupil.y - centre.y) / width)
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }
}
