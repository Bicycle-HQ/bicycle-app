import Base
import Stage
import Work
import Foundation

@MainActor
package final class RegistryBrowserTabCanvases: BrowserTabCanvases {
    private let registry: CanvasCoordinatorRegistry

    package init(registry: CanvasCoordinatorRegistry) {
        self.registry = registry
    }

    /// The person asked for it, so the tab is theirs, like one from the New browser tab button.
    package func openBrowserTab(at url: URL, onBoard boardID: UUID) -> Bool? {
        guard let coordinator = registry.coordinator(for: boardID) else { return nil }
        return (try? coordinator.revealBrowserTab(url: url, author: .user)) != nil
    }
}
