import Foundation

@MainActor
public protocol BrowserTabSource: AnyObject {
    /// Most recently used first.
    func tabs(in scope: String) -> [BrowserPageDriver]
    /// Throws with a sentence the agent can read.
    func openTab(at url: URL, in scope: String) async throws -> BrowserPageDriver
}

/// The app asks the person and waits up to one minute; no answer is no.
@MainActor
public protocol SubmitConsent: AnyObject {
    func approveSubmit(_ request: SubmitRequest, scope: String) async -> Bool
}

public struct SubmitRequest: Sendable, Equatable {
    public var page: URL?
    /// The button, or the field Enter was pressed in.
    public var control: String

    public init(page: URL?, control: String) {
        self.page = page
        self.control = control
    }

    public var question: String {
        let name = control.trimmingCharacters(in: .whitespacesAndNewlines)
        let shown = name.isEmpty ? "the form" : "'\(name.count > 60 ? String(name.prefix(59)) + "…" : name)'"
        if let host = page?.host, !host.isEmpty { return "Submit \(shown) on \(host)?" }
        return "Submit \(shown)?"
    }
}

public struct BrowserToolError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}
