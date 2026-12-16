import AppKit

/// The Mac's own Terminal app.
enum MacTerminal {
    static var app: URL {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
    }
}
