import AppKit

/// Wispr Flow pastes via a synthetic ⌘V; a synthetic event carries the poster's pid, a physical press does not.
enum DictationPaste {
    /// Prefixes: Wispr Flow posts from a helper app inside its bundle.
    static let dictationBundlePrefixes = [
        "com.electron.wispr-flow",
    ]

    static func dictationApp(posting event: NSEvent?) -> NSRunningApplication? {
        guard let event, event.type == .keyDown, let cgEvent = event.cgEvent else { return nil }
        let pid = pid_t(cgEvent.getIntegerValueField(.eventSourceUnixProcessID))
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier,
              let app = NSRunningApplication(processIdentifier: pid),
              let bundleID = app.bundleIdentifier,
              dictationBundlePrefixes.contains(where: { bundleID.hasPrefix($0) }) else { return nil }
        return app
    }

    /// Read at once: the app restores the old clipboard a moment after its ⌘V.
    static func dictatedText() -> String? {
        let text = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (text?.isEmpty ?? true) ? nil : text
    }
}
