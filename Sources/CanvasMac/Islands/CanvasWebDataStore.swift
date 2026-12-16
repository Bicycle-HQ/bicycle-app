import WebKit

/// Persistent on purpose, never `.nonPersistent()`: logins must survive relaunches. Only the web-view island uses it.
@MainActor
enum CanvasWebDataStore {
    /// Never change it: that would orphan every site's saved state.
    private static let identifier = UUID(uuidString: "6F3A1C2E-8B4D-4E9A-9C7F-2D1B5A6E0F34")!

    static let shared: WKWebsiteDataStore = {
        if #available(macOS 14.0, *) {
            return WKWebsiteDataStore(forIdentifier: identifier)
        } else {
            return .default()
        }
    }()
}
