import Base
import Foundation

/// Read from the bundle, not pasted into Swift, so the prompt and the renderer regenerate together (`make openui-bundle`).
public enum OpenUIPrompt {

    static let resourceDirectory = "OpenUIIsland"
    static let resourceName = "system-prompt.txt"

    /// Nil means the bundle was built without `make openui-bundle`; traced loudly because the symptom (garbled documents) hides the cause.
    public static func load() -> String? {
        guard let directory = CanvasResources.bundle.url(forResource: resourceDirectory, withExtension: nil) else {
            Trace.line("openui prompt MISSING — \(resourceDirectory) is not in \(CanvasResources.bundle.bundlePath)")
            return nil
        }
        let url = directory.appendingPathComponent(resourceName)
        guard let text = try? String(contentsOf: url, encoding: .utf8), !text.isEmpty else {
            Trace.line("openui prompt MISSING — no readable \(resourceName) at \(url.path)")
            return nil
        }
        Trace.line("openui prompt loaded chars=\(text.count)")
        return text
    }
}
