import Foundation
import Observation

/// Memory only: a relaunched board shows the island's address until the page loads again.
@MainActor
@Observable
final class IslandPageTitles {
    static let shared = IslandPageTitles()

    private(set) var titles: [String: String] = [:]

    func set(_ title: String, for islandID: String) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, titles[islandID] != trimmed else { return }
        titles[islandID] = trimmed
    }

    func title(for islandID: String) -> String? { titles[islandID] }

    @discardableResult
    func forget(islands: Set<String>) -> Int {
        let before = titles.count
        titles = titles.filter { !islands.contains($0.key) }
        return before - titles.count
    }
}
