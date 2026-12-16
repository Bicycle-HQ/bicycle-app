import Foundation
import Base

/// Turns island chrome gestures into `CanvasWrite`s; each gesture end writes once. On `.stale` the
/// gesture's delta is reapplied on the current object, so a concurrent edit survives.
public final class IslandFrameController {

    public typealias Writer = (CanvasWrite) -> ApplyResult

    /// Also read at commit time, so a move never carries stale values for fields the gesture did not touch.
    public typealias Reader = (String) -> CanvasObject?

    /// Canvas units. Global fallback; resizes clamp to `minSizeProvider`.
    public static let minWidth: Double = 240
    /// Canvas units. Global fallback; resizes clamp to `minSizeProvider`.
    public static let minHeight: Double = 160

    /// Per-object minimum size, set by the owner, which knows the native island catalog.
    public var minSizeProvider: (String) -> BoardSize = { _ in
        BoardSize(width: IslandFrameController.minWidth, height: IslandFrameController.minHeight)
    }

    /// One race needs one retry; this absorbs a short burst without spinning forever.
    private static let maxRebaseAttempts = 8

    /// The corner opposite the dragged one stays fixed.
    public enum Corner: Sendable, Equatable, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private let read: Reader
    private let write: Writer

    private var dragSession: GestureSession?
    private var resizeSession: GestureSession?

    public init(read: @escaping Reader, write: @escaping Writer) {
        self.read = read
        self.write = write
    }

    // MARK: - Live overlay

    /// Non-nil only while a gesture is live for this id.
    public func overlayFrame(for id: String) -> BoardRect? {
        if let dragSession, dragSession.id == id { return dragSession.liveFrame }
        if let resizeSession, resizeSession.id == id { return resizeSession.liveFrame }
        return nil
    }

    public func isGestureActive(for id: String) -> Bool {
        overlayFrame(for: id) != nil
    }

    // MARK: - Drag

    public func beginDrag(id: String) {
        guard let object = read(id) else { return }
        dragSession = GestureSession(id: id, originalFrame: object.frame, baseRevision: object.revision, corner: nil)
    }

    /// The first call anchors the pointer; later calls move by the motion since that anchor.
    public func drag(to canvasPoint: BoardPoint) {
        guard var session = dragSession else { return }
        let anchor = session.pointerAnchor ?? canvasPoint
        session.pointerAnchor = anchor
        session.liveFrame = session.originalFrame.offsetBy(
            dx: canvasPoint.x - anchor.x,
            dy: canvasPoint.y - anchor.y
        )
        dragSession = session
    }

    public func endDrag() {
        guard let session = dragSession else { return }
        dragSession = nil
        commit(session)
    }

    // MARK: - Resize

    public func beginResize(id: String, corner: Corner) {
        guard let object = read(id) else { return }
        resizeSession = GestureSession(id: id, originalFrame: object.frame, baseRevision: object.revision, corner: corner)
    }

    /// Recomputed from the original frame each call, pivoted on the opposite corner.
    public func resize(to canvasPoint: BoardPoint) {
        guard var session = resizeSession, let corner = session.corner else { return }
        let minSize = minSizeProvider(session.id)
        session.liveFrame = Self.resizedFrame(from: session.originalFrame, corner: corner, to: canvasPoint, minSize: minSize)
        resizeSession = session
    }

    public func endResize() {
        guard let session = resizeSession else { return }
        resizeSession = nil
        commit(session)
    }

    static func resizedFrame(
        from frame: BoardRect,
        corner: Corner,
        to point: BoardPoint,
        minSize: BoardSize = BoardSize(width: minWidth, height: minHeight)
    ) -> BoardRect {
        let pivot: BoardPoint
        let rawWidth: Double
        let rawHeight: Double
        switch corner {
        case .bottomRight:
            pivot = BoardPoint(x: frame.minX, y: frame.minY)
            rawWidth = point.x - pivot.x
            rawHeight = point.y - pivot.y
        case .bottomLeft:
            pivot = BoardPoint(x: frame.maxX, y: frame.minY)
            rawWidth = pivot.x - point.x
            rawHeight = point.y - pivot.y
        case .topRight:
            pivot = BoardPoint(x: frame.minX, y: frame.maxY)
            rawWidth = point.x - pivot.x
            rawHeight = pivot.y - point.y
        case .topLeft:
            pivot = BoardPoint(x: frame.maxX, y: frame.maxY)
            rawWidth = pivot.x - point.x
            rawHeight = pivot.y - point.y
        }

        // Clamp before deriving the origin, or the opposite edge drifts past the pivot below the minimum.
        let width = max(rawWidth, minSize.width)
        let height = max(rawHeight, minSize.height)

        let originX: Double
        switch corner {
        case .bottomRight, .topRight: originX = pivot.x
        case .bottomLeft, .topLeft: originX = pivot.x - width
        }
        let originY: Double
        switch corner {
        case .bottomRight, .bottomLeft: originY = pivot.y
        case .topRight, .topLeft: originY = pivot.y - height
        }

        return BoardRect(x: originX, y: originY, width: width, height: height)
    }

    // MARK: - Minimize

    public func toggleMinimized(id: String) {
        guard let object = read(id), let island = object.island else { return }
        var candidate = object
        var payload = island
        payload.minimized.toggle()
        candidate.island = payload

        var result = write(CanvasWrite(op: .update(candidate), baseRevision: object.revision, author: .user))
        var attempts = 0
        while case let .stale(current) = result, attempts < Self.maxRebaseAttempts {
            attempts += 1
            // Flip whatever the current value is: a toggle commutes with whatever beat it.
            guard var currentPayload = current.island else { return }
            currentPayload.minimized.toggle()
            var rebased = current
            rebased.island = currentPayload
            result = write(CanvasWrite(op: .update(rebased), baseRevision: current.revision, author: .user))
        }
    }

    // MARK: - Commit + rebase

    private func commit(_ session: GestureSession) {
        guard let object = read(session.id) else { return }
        let delta = FrameDelta(from: session.originalFrame, to: session.liveFrame)
        let minSize = minSizeProvider(session.id)

        var candidate = object
        candidate.frame = session.liveFrame
        var result = write(CanvasWrite(op: .update(candidate), baseRevision: session.baseRevision, author: .user))

        var attempts = 0
        while case let .stale(current) = result, attempts < Self.maxRebaseAttempts {
            attempts += 1
            var rebased = current
            rebased.frame = delta.applied(to: current.frame, minSize: minSize)
            result = write(CanvasWrite(op: .update(rebased), baseRevision: current.revision, author: .user))
        }
    }

    // MARK: - Session state

    private struct GestureSession {
        let id: String
        let originalFrame: BoardRect
        var liveFrame: BoardRect
        let baseRevision: Int
        let corner: Corner?
        /// `nil` until the first point, so the gesture does not jump from the frame's start.
        var pointerAnchor: BoardPoint?

        init(id: String, originalFrame: BoardRect, baseRevision: Int, corner: Corner?) {
            self.id = id
            self.originalFrame = originalFrame
            self.liveFrame = originalFrame
            self.baseRevision = baseRevision
            self.corner = corner
            self.pointerAnchor = nil
        }
    }
}

/// A gesture's shape independent of its base frame, so a commit can reapply it on the object a stale write returned.
private struct FrameDelta {
    let dx: Double
    let dy: Double
    let dWidth: Double
    let dHeight: Double

    init(from original: BoardRect, to live: BoardRect) {
        dx = live.minX - original.minX
        dy = live.minY - original.minY
        dWidth = live.width - original.width
        dHeight = live.height - original.height
    }

    /// Clamped again: `base` may not have a size a resize already clamped.
    func applied(to base: BoardRect, minSize: BoardSize = BoardSize(width: IslandFrameController.minWidth, height: IslandFrameController.minHeight)) -> BoardRect {
        let width = max(base.width + dWidth, minSize.width)
        let height = max(base.height + dHeight, minSize.height)
        return BoardRect(x: base.minX + dx, y: base.minY + dy, width: width, height: height)
    }
}
