import Foundation

/// Points in canvas coordinates, so the stroke stays on its items through pan and zoom.
public struct LaserStroke: Sendable, Equatable {
    public var points: [BoardPoint]

    public init(points: [BoardPoint]) {
        self.points = points
    }
}

/// Held until the reply opens, then cleared (`BoardCanvasCoordinator.resetCues`).
public struct LaserMarks: Sendable, Equatable {
    public let strokeCount: Int
    /// `nil` before the first capture finishes or when capture failed.
    public let imagePNG: Data?
    /// The turn does not wait for it (its context read is synchronous); it is only traced.
    public let capturePending: Bool
    /// Resolved when the newest stroke ended (`LaserSession`).
    public let resolution: LaserResolution?
    /// Names these marks: a new stroke, an undo or a clear makes a new capture, so one turn takes each once.
    public let capture: UUID

    public init(strokeCount: Int, imagePNG: Data?, capturePending: Bool = false,
                resolution: LaserResolution? = nil, capture: UUID = UUID()) {
        self.strokeCount = strokeCount
        self.imagePNG = imagePNG
        self.capturePending = capturePending
        self.resolution = resolution
        self.capture = capture
    }

    /// Text only when confident and no capture is running (screenshot and text must agree); otherwise the screenshot goes.
    public var sendsImage: Bool {
        !(resolution?.confident == true && !capturePending)
    }

    /// For the `turn timing laser=` trace.
    public var turnMode: String { sendsImage ? "image" : "text" }

    /// nil when the image does not go.
    public var fallbackReason: String? {
        guard sendsImage else { return nil }
        guard let resolution else { return "unresolved" }
        return resolution.confident ? "pending" : resolution.reason
    }

    /// Confident: "Pointed at with the laser: …"; otherwise hints pointing at the screenshot.
    public var promptLines: [String] {
        guard let resolution, !resolution.targets.isEmpty else { return [] }
        let preface = sendsImage ? Self.hintPreface : Self.pointedPreface
        return resolution.targets.map { target in
            preface + "\(target.label) (\(target.id)) [\(target.how.rawValue)]"
                + (target.islandName.map { ", in island \($0)" } ?? "")
        }
    }

    public static let pointedPreface = "Pointed at with the laser: "
    public static let hintPreface = "Maybe pointed at with the laser (check the screenshot): "
}
