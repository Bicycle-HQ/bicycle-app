import Foundation
#if canImport(Observation)
import Observation
#endif
import Base
import RuntimeCore

/// The app supplies one (`WindowCapture`), so Stage never imports a capture framework.
public protocol CanvasCapturing: Sendable {
    /// nil when it cannot capture. Never throws and never blocks the turn.
    func capture() async -> Data?
}

public struct NoCanvasCapture: CanvasCapturing {
    public init() {}
    public func capture() async -> Data? { nil }
}

/// Each finished stroke recaptures the window; a newer stroke cancels a running capture. The reply
/// opening clears both.
@MainActor
@Observable
public final class LaserSession {
    public private(set) var isOn = false
    public private(set) var strokes: [LaserStroke] = []
    public private(set) var screenshot: Data?
    /// A reply opened since the laser was turned on or last marked.
    public private(set) var usedSinceMarked = false
    public private(set) var resolution: LaserResolution?
    @ObservationIgnored public var onChange: (() -> Void)?
    /// Runs on the main actor at each stroke's end. nil: every turn sends the screenshot.
    @ObservationIgnored public var resolver: (@MainActor (LaserStroke) -> LaserStrokeResult?)?
    @ObservationIgnored private var strokeResults: [LaserStrokeResult?] = []

    @ObservationIgnored private let capturer: any CanvasCapturing
    @ObservationIgnored private var pendingCapture: Task<Void, Never>?
    /// Outlives `strokes` when the laser is turned off.
    @ObservationIgnored private var screenshotStrokes = 0
    /// Bumped by every stroke and clear, so a stale capture is dropped and a turn takes each capture once.
    @ObservationIgnored private var generation = 0 {
        didSet { capture = UUID() }
    }
    @ObservationIgnored private var capture = UUID()

    /// Nanoseconds; one frame at 60 Hz so the stroke is on screen before capture.
    static let frameWait: UInt64 = 17_000_000

    public init(capturer: any CanvasCapturing) {
        self.capturer = capturer
    }

    public var marks: LaserMarks? {
        guard screenshot != nil || !strokes.isEmpty else { return nil }
        return LaserMarks(strokeCount: max(strokes.count, screenshotStrokes), imagePNG: screenshot,
                          capturePending: pendingCapture != nil, resolution: resolution, capture: capture)
    }

    /// Automatic event alerts wait while the person is pointing.
    public var holdsEvents: Bool {
        marks != nil || (isOn && !usedSinceMarked)
    }

    public func setOn(_ on: Bool) {
        guard on != isOn else { return }
        isOn = on
        if on { usedSinceMarked = false }
        Trace.line("laser \(on ? "on" : "off")")
        if !on, !strokes.isEmpty, pendingCapture == nil { strokes = []; strokeResults = [] }
        onChange?()
    }

    public func strokeEnded(_ stroke: LaserStroke) {
        guard isOn, !stroke.points.isEmpty else { return }
        strokes.append(stroke)
        usedSinceMarked = false
        let count = strokes.count
        Trace.line("laser stroke ended points=\(stroke.points.count) strokes=\(count)")
        let start = Date()
        let result = resolver?(stroke)
        strokeResults.append(result)
        if let result { Self.traceStroke(result, index: count) }
        recombine(ms: Date().timeIntervalSince(start) * 1000)
        startCapture(strokeCount: count)
        onChange?()
    }

    /// Returns false when off or with no strokes, so ⌘Z falls through to other handlers.
    @discardableResult
    public func undoLastStroke() -> Bool {
        guard isOn, !strokes.isEmpty else { return false }
        strokes.removeLast()
        if !strokeResults.isEmpty { strokeResults.removeLast() }
        Trace.line("laser undo strokes=\(strokes.count)")
        recombine(ms: 0)
        screenshot = nil
        screenshotStrokes = 0
        if strokes.isEmpty {
            pendingCapture?.cancel()
            pendingCapture = nil
            generation += 1
        } else {
            startCapture(strokeCount: strokes.count)
        }
        onChange?()
        return true
    }

    /// cov = share of stroke points on the target's frame (circled = 1.00); near = gap from the stroke's box.
    static func traceStroke(_ result: LaserStrokeResult, index: Int) {
        let f2 = { (v: Double) in String(format: "%.2f", v) }
        let box = result.bounds.map { "(\(Int($0.minX)),\(Int($0.minY)),\(Int($0.width))x\(Int($0.height)))" } ?? "none"
        let targets = result.hits.map { "\($0.id):\($0.how.rawValue):\(f2(result.coverage[$0.id] ?? 0))" }
            .joined(separator: ",")
        let near = result.near.map { "\($0.id):\(Int($0.distance.rounded()))" }.joined(separator: ",")
        var line = "laser stroke resolve n=\(index) kind=\(result.kind) bbox=\(box) points=\(result.pointCount)"
            + " targets=[\(targets)] near=[\(near)] reason=\(result.reason ?? "ok")"
        if let blocked = result.blockedReason { line += " blocked=\(blocked)" }
        Trace.line(line)
    }

    private func recombine(ms: Double) {
        let results = strokeResults.compactMap { $0 }
        guard !strokes.isEmpty, resolver != nil, !results.isEmpty else {
            resolution = nil
            return
        }
        let resolution = LaserTargets.combine(results)
        self.resolution = resolution
        var line = "laser resolve strokes=\(strokes.count) targets=\(resolution.targets.count)"
            + " confident=\(resolution.confident) reason=\(resolution.reason)"
            + " top=\(resolution.targets.first?.id ?? "none") ms=\(String(format: "%.2f", ms))"
        if let island = resolution.blockerIslandID { line += " blocker=\(island)" }
        if !resolution.spill.isEmpty {
            line += " spill=" + resolution.spill.sorted { $0.key < $1.key }
                .map { "\($0.key):\(String(format: "%.2f", $0.value))" }.joined(separator: ",")
        }
        if resolution.ignored > 0 { line += " ignored=\(resolution.ignored)" }
        Trace.line(line)
    }

    private func startCapture(strokeCount count: Int) {
        pendingCapture?.cancel()
        generation += 1
        let current = generation
        let capturer = capturer
        pendingCapture = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.frameWait)
            guard !Task.isCancelled else { return }
            let png = await capturer.capture()
            guard let self, !Task.isCancelled, current == self.generation else { return }
            self.pendingCapture = nil
            if let png {
                self.screenshot = png
                self.screenshotStrokes = count
            }
            // Save the image before hiding the marks; a failed capture also releases them.
            if !self.isOn { self.strokes = []; self.strokeResults = [] }
            self.onChange?()
        }
    }

    public func clear(reason: String) {
        if !usedSinceMarked {
            usedSinceMarked = true
            if strokes.isEmpty, screenshot == nil, pendingCapture == nil { onChange?() }
        }
        guard !strokes.isEmpty || screenshot != nil || pendingCapture != nil else { return }
        resolution = nil
        strokeResults = []
        pendingCapture?.cancel()
        pendingCapture = nil
        generation += 1
        strokes = []
        screenshot = nil
        screenshotStrokes = 0
        Trace.line("laser cleared reason=\(reason)")
        onChange?()
    }
}
