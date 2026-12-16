import AppKit
import SwiftUI

/// Closing it early finishes nothing, so it shows again on the next launch.
@MainActor
final class OnboardingPanel: NSObject, NSWindowDelegate {
    static let shared = OnboardingPanel()

    /// Clamped to the screen so a small display can still hold it.
    static let minimumSize = NSSize(width: 1040, height: 720)

    private var window: NSWindow?
    private var flow: OnboardingFlow?
    private weak var app: AppModel?

    /// The knowledge base waits while this is true.
    var isShowing: Bool { window != nil }

    func show(app: AppModel) {
        self.app = app
        if window == nil {
            let flow = OnboardingFlow(app: app)
            flow.onFinish = { [weak self] in self?.finish() }
            self.flow = flow
            // No fixed frame: the scene fills the window from a GeometryReader.
            let hosting = NSHostingController(rootView: OnboardingScene(flow: flow))
            hosting.sizingOptions = []
            let window = NSWindow(contentViewController: hosting)
            window.title = "Welcome to Bicycle"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.isReleasedWhenClosed = false
            window.delegate = self
            // Maximized, not a full-screen space: the menu bar and Dock stay.
            if let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
                window.contentMinSize = NSSize(width: min(Self.minimumSize.width, visible.width),
                                               height: min(Self.minimumSize.height, visible.height))
                window.setFrame(visible, display: false)
            } else {
                window.contentMinSize = Self.minimumSize
                window.setContentSize(Self.minimumSize)
                window.center()
            }
            self.window = window
        }
        app.updateKnowledgeBaseHold()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        MainWindowHold.orderOut()
    }

    private func finish() {
        window?.close()
        MainWindowHold.end()
        guard let main = MainWindowHold.mainWindow else { return }
        MainWindowPlacement.maximize(main)
        main.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        flow?.stop()
        flow = nil
        window = nil
        app?.updateKnowledgeBaseHold()
        MainWindowHold.end()
    }
}
