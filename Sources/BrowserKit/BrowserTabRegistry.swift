import Foundation

/// A tab is here only while its web view exists, so a tool never acts on a page nobody can see.
@MainActor
public final class BrowserTabRegistry {
    public static let shared = BrowserTabRegistry()

    private var drivers: [String: BrowserPageDriver] = [:]
    private var scopes: [String: String] = [:]

    public init() {}

    public func register(_ driver: BrowserPageDriver, scope: String) {
        drivers[driver.id] = driver
        scopes[driver.id] = scope
    }

    /// Only when `driver` is still registered: a view torn down after its replacement leaves the new one.
    public func unregister(id: String, driver: BrowserPageDriver? = nil) {
        if let driver, drivers[id] !== driver { return }
        drivers[id] = nil
        scopes[id] = nil
    }

    public func driver(id: String) -> BrowserPageDriver? { drivers[id] }

    public func scope(of id: String) -> String? { scopes[id] }

    /// Most recently used first.
    public func drivers(in scope: String) -> [BrowserPageDriver] {
        drivers.values
            .filter { scopes[$0.id] == scope && $0.webView != nil }
            .sorted { $0.lastUsed > $1.lastUsed }
    }
}
