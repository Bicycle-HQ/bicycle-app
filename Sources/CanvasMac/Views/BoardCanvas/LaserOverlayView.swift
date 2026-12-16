import AppKit
import Base
import Stage
import SwiftUI

/// Off, `hitTest` returns nil so clicks pass through. Points are in canvas coordinates, so strokes survive pan and zoom.
struct LaserOverlayView: NSViewRepresentable {
    let laser: LaserSession
    /// Read in `BaseCanvasView.body`, so a change updates the view.
    let isOn: Bool
    let strokes: [LaserStroke]
    let viewport: CanvasViewport

    func makeNSView(context: Context) -> OverlayView {
        let view = OverlayView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: OverlayView, context: Context) {
        view.laser = laser
        if view.isOn != isOn {
            view.isOn = isOn
            view.window?.invalidateCursorRects(for: view)
        }
        view.strokes = strokes
        view.viewport = viewport
        view.needsDisplay = true
    }

    final class OverlayView: NSView {
        weak var laser: LaserSession?
        var isOn = false {
            didSet {
                if !isOn { drawing = nil }
                updateUndoMonitor()
            }
        }
        var strokes: [LaserStroke] = []
        var viewport = CanvasViewport()
        private var drawing: [BoardPoint]?
        /// App-local monitor, not the responder chain: a focused `WKWebView` takes ⌘Z first. Consumes ⌘Z only when a stroke was undone.
        private var undoMonitor: Any?

        /// Yellow, so the prompt's "marks in yellow" is true of the screenshot.
        static let color = NSColor(red: 1, green: 196 / 255, blue: 0, alpha: 0.6)

        override var isFlipped: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateUndoMonitor()
        }

        private func updateUndoMonitor() {
            let wanted = isOn && window != nil
            if wanted, undoMonitor == nil {
                undoMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self, event.window === self.window, Self.isUndo(event),
                          let laser = self.laser, laser.undoLastStroke() else { return event }
                    // Drawn now, so the stroke is off screen when the session captures the window a frame later.
                    self.strokes = laser.strokes
                    self.display()
                    return nil
                }
            } else if !wanted, let undoMonitor {
                NSEvent.removeMonitor(undoMonitor)
                self.undoMonitor = nil
            }
        }

        private static func isUndo(_ event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            return flags == [.command] && event.charactersIgnoringModifiers?.lowercased() == "z"
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            isOn ? super.hitTest(point) : nil
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { isOn }

        override func resetCursorRects() {
            if isOn { addCursorRect(bounds, cursor: .crosshair) }
        }

        override func mouseDown(with event: NSEvent) {
            guard isOn else { return super.mouseDown(with: event) }
            drawing = [canvasPoint(event)]
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            guard isOn, drawing != nil else { return super.mouseDragged(with: event) }
            drawing?.append(canvasPoint(event))
            needsDisplay = true
        }

        override func mouseUp(with event: NSEvent) {
            guard isOn, let points = drawing else { return super.mouseUp(with: event) }
            drawing = nil
            laser?.strokeEnded(LaserStroke(points: points + [canvasPoint(event)]))
            // Drawn now, so the stroke is on screen when the session captures the window a frame later.
            if let laser { strokes = laser.strokes }
            display()
        }

        override func draw(_ dirtyRect: NSRect) {
            let all = strokes.map(\.points) + (drawing.map { [$0] } ?? [])
            guard !all.isEmpty else { return }
            Self.color.setStroke()
            for points in all {
                let path = NSBezierPath()
                path.lineWidth = max(4, 10 * viewport.zoom)
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                for (index, point) in points.enumerated() {
                    let screen = viewport.toScreen(point).cgPoint
                    if index == 0 { path.move(to: screen) } else { path.line(to: screen) }
                }
                if points.count == 1, let only = points.first {
                    path.line(to: viewport.toScreen(only).cgPoint)
                }
                path.stroke()
            }
        }

        private func canvasPoint(_ event: NSEvent) -> BoardPoint {
            viewport.toCanvas(BoardPoint(convert(event.locationInWindow, from: nil)))
        }
    }
}
