import AppKit
import Base
import Foundation
import Runtime

/// WebKit asks the host for a new window on `target="_blank"`/`window.open`; without an answer the click is dropped. Only http(s) and `mailto:` open.
enum ExternalLinkOpener {

    static func opens(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "mailto" || (try? PreviewBrowserURLPolicy.validatedURL(url)) != nil
    }

    @MainActor
    static func open(_ url: URL, surface: String, via: String, detail: String) {
        guard opens(url) else {
            let scheme = url.scheme?.lowercased() ?? ""
            Trace.line("\(surface) link not opened \(detail) via=\(via) url=\(url.absoluteString)"
                       + " reason=scheme \(scheme.isEmpty ? "none" : scheme) is not opened from \(surface)")
            return
        }
        Trace.line("\(surface) link opened in browser \(detail) via=\(via) url=\(url.absoluteString)")
        NSWorkspace.shared.open(url)
    }
}
