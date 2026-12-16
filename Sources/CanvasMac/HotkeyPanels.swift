import AppKit
import SwiftUI

// Panels, so the global key never orders the main window forward. `.nonactivatingPanel` is load-bearing.

/// `NSPanel` refuses key status for a borderless window by default.
private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Never takes key focus or a click: the person is mid-sentence in another app.
@MainActor
final class RecordingHUDController {
    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    func showRecording(boardName: String) {
        show(AnyView(RecordingHUD(boardName: boardName)), dismissAfter: nil)
    }

    func showRefusal(_ reason: String) {
        show(AnyView(HotkeyRefusalHUD(reason: reason)), dismissAfter: 2.5)
    }

    func showNotice(_ text: String, systemImage: String) {
        show(AnyView(HotkeyRefusalHUD(reason: text, systemImage: systemImage, warns: false)), dismissAfter: 1.5)
    }

    func hide() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
    }

    private func show(_ content: AnyView, dismissAfter: TimeInterval?) {
        hide()

        let hosting = NSHostingView(rootView: content)
        hosting.layout()
        let size = hosting.fittingSize

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hosting
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        // The pointer's screen, not the main screen.
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - size.width / 2,
                y: frame.maxY - size.height - 80
            ))
        }

        // Must appear without Canvas becoming the active app.
        panel.orderFrontRegardless()
        self.panel = panel

        guard let dismissAfter else { return }
        let work = DispatchWorkItem { [weak self] in self?.hide() }
        dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + dismissAfter, execute: work)
    }
}

/// Takes key focus for the panel but never orders the main window forward.
@MainActor
final class BriefPanelController {
    private var panel: NSPanel?

    var isOpen: Bool { panel?.isVisible == true }

    /// `model` is explicit: a panel outside the main window inherits no SwiftUI environment.
    func show(model: AppModel, targetName: String) {
        if let panel {
            panel.makeKeyAndOrderFront(nil)
            return
        }

        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 200),
            styleMask: [.nonactivatingPanel, .titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.title = "Brief"
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let content = HotkeyBriefBox(targetName: targetName) { [weak self] in self?.close() }
            .environment(model)
        let hosting = NSHostingView(rootView: content)
        panel.contentView = hosting
        panel.setContentSize(hosting.fittingSize)
        panel.center()

        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
    }

    func close() {
        panel?.orderOut(nil)
        panel = nil
    }
}
