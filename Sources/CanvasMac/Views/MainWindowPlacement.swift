import AppKit
import SwiftUI

/// Maximized (not full-screen) once per launch: `defaultWindowPlacement` covers only the first launch, then SwiftUI restores the saved frame.
@MainActor
enum MainWindowPlacement {
    static func maximize(_ window: NSWindow) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        guard window.frame != visible else { return }
        window.setFrame(visible, display: true)
    }

    /// A window the person resizes stays that size until the next launch.
    fileprivate static var maximizedThisLaunch = false
}

struct MaximizeOnLaunch: NSViewRepresentable {
    func makeNSView(context: Context) -> ProbeView { ProbeView() }
    func updateNSView(_ nsView: ProbeView, context: Context) {}

    final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, MainWindowHold.isOn { MainWindowHold.conceal(window) }
            guard window != nil, !MainWindowPlacement.maximizedThisLaunch else { return }
            MainWindowPlacement.maximizedThisLaunch = true
            // After SwiftUI has applied the restored frame, or it wins.
            DispatchQueue.main.async { [weak self] in
                guard let window = self?.window else { return }
                MainWindowPlacement.maximize(window)
            }
        }
    }
}

/// Hides the main window while first-launch onboarding is open. The window still exists, so `AppModel.start` runs.
@MainActor
enum MainWindowHold {
    private(set) static var isOn = false

    static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true || $0.title == "Bicycle" }
    }

    static func begin() {
        isOn = true
        if let window = mainWindow { conceal(window) }
    }

    static func conceal(_ window: NSWindow) {
        window.alphaValue = 0
        window.ignoresMouseEvents = true
    }

    /// Call only once onboarding is showing.
    static func orderOut() {
        guard isOn, let window = mainWindow else { return }
        conceal(window)
        window.orderOut(nil)
    }

    static func end() {
        guard isOn else { return }
        isOn = false
        guard let window = mainWindow else { return }
        window.alphaValue = 1
        window.ignoresMouseEvents = false
        MainWindowPlacement.maximize(window)
        window.makeKeyAndOrderFront(nil)
    }
}
