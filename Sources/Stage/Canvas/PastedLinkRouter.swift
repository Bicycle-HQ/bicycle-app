import Base
import Foundation

/// A handler that accepts a link owns it, including falling back to the preview.
@MainActor
public protocol PastedLinkHandler: AnyObject {
    func accepts(_ url: URL) -> Bool
    func open(_ url: URL, islandID: String, on coordinator: BoardCanvasCoordinator) throws
}

/// Handlers are tried in order; unaccepted links open the Preview island. A new kind of link is a new handler, not a call-site branch.
@MainActor
public struct PastedLinkRouter {
    public let handlers: [any PastedLinkHandler]

    public init(handlers: [any PastedLinkHandler]) {
        self.handlers = handlers
    }

    public func handler(for url: URL) -> (any PastedLinkHandler)? {
        handlers.first { $0.accepts(url) }
    }

    /// `url` is already validated against `trust` by the caller.
    public func open(_ url: URL, trust: PreviewTrust, islandID: String,
                     on coordinator: BoardCanvasCoordinator) throws {
        if let handler = handler(for: url) {
            try handler.open(url, islandID: islandID, on: coordinator)
            return
        }
        // A pasted public link is the user's own browsing, so it opens as a full browser tab.
        let openTrust: PreviewTrust = trust == .web ? .browser : trust
        try coordinator.revealPreview(url: url.absoluteString, title: url.host ?? url.absoluteString,
                                      viewport: .desktop, trust: openTrust, islandID: islandID)
    }
}
