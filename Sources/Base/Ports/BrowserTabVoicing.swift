import Foundation

/// The browser tab in view, for the voice model. One step per reply, through the agents' tools, so a submit still asks first.
@MainActor
public protocol BrowserTabVoicing: AnyObject, Sendable {
    /// From the last load or action; never calls into the page. Nil when not a live tab or no snapshot yet.
    func latestSnapshot(tabID: String) -> String?

    /// Runs one voice page tool and returns its outcome line. `isError`: nothing was done.
    func runVoiceTool(_ name: String, arguments: [String: String],
                      tabID: String) async -> (text: String, isError: Bool)

    /// The ones among `ids` with a web view on screen, in that order.
    func liveTabs(among ids: [String]) -> [BrowserTabSummary]

    /// False, with nothing done, when the tab is not live.
    func load(_ url: URL, inTab tabID: String) -> Bool
}

public extension BrowserTabVoicing {
    func liveTabs(among ids: [String]) -> [BrowserTabSummary] { [] }
    func load(_ url: URL, inTab tabID: String) -> Bool { false }
}

public struct BrowserTabSummary: Sendable, Equatable {
    /// Island id.
    public var id: String
    /// Empty while it has none.
    public var title: String
    public var url: String

    public init(id: String, title: String, url: String) {
        self.id = id
        self.title = title
        self.url = url
    }

    public var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Host, else the address, else "blank tab" (never "untitled").
    public var untitledName: String {
        let address = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if let host = URL(string: address)?.host, !host.isEmpty { return host }
        return address.isEmpty ? "blank tab" : String(address.prefix(80))
    }
}
