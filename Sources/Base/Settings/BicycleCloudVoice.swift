import Foundation

/// A voice named by Canvas, mapped onto whichever Nari Bicycle reaches. Canvas sends only its own id; Bicycle resolves it.
public struct BicycleCloudVoice: Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let displayName: String
    public let selfHostedID: String
    public let cloudID: String
    /// An expressive voice reads inline cues like `[calm]`; Canvas strips them from what it shows or saves. False for the nine.
    public let expressive: Bool

    public init(id: String, displayName: String, selfHostedID: String, cloudID: String,
                expressive: Bool = false) {
        self.id = id
        self.displayName = displayName
        self.selfHostedID = selfHostedID
        self.cloudID = cloudID
        self.expressive = expressive
    }

    /// Pairs are guesses by name register; only `Maya` (`vivian`) is grounded.
    public static let all = [
        BicycleCloudVoice(id: "maya", displayName: "Maya", selfHostedID: "vivian", cloudID: "vivian"),
        BicycleCloudVoice(id: "arlo", displayName: "Arlo", selfHostedID: "aiden", cloudID: "austin"),
        BicycleCloudVoice(id: "gus", displayName: "Gus", selfHostedID: "uncle_fu", cloudID: "graham"),
        BicycleCloudVoice(id: "juno", displayName: "Juno", selfHostedID: "ono_anna", cloudID: "nina"),
        BicycleCloudVoice(id: "lia", displayName: "Lia", selfHostedID: "sohee", cloudID: "iris"),
        BicycleCloudVoice(id: "nico", displayName: "Nico", selfHostedID: "dylan", cloudID: "luke"),
        BicycleCloudVoice(id: "reed", displayName: "Reed", selfHostedID: "eric", cloudID: "evan"),
        BicycleCloudVoice(id: "soren", displayName: "Soren", selfHostedID: "ryan", cloudID: "scott"),
        BicycleCloudVoice(id: "wren", displayName: "Wren", selfHostedID: "serena", cloudID: "simone"),
    ]

    /// Paul, a Fish voice (`BUILTIN_FISH_VOICES`), not one of the nine. The fallback of `resolve`.
    public static let defaultID = "paul"
    public static let samplePhrase = "Here's what I found, and here's the part that matters."

    /// Keeps an id the nine or Bicycle's last list (`offered`) contains; anything else is the default.
    public static func resolve(_ stored: String) -> String {
        let trimmed = stored.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return offered.contains { $0.id == trimmed } ? trimmed : defaultID
    }

    /// By Bicycle's last list. An unknown id is not expressive.
    public static func isExpressive(_ id: String) -> Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return offered.first { $0.id == trimmed }?.expressive ?? false
    }

    /// Nil for an id nobody offers.
    public static func displayName(for id: String) -> String? {
        offered.first { $0.id == id }?.displayName
    }

    // MARK: - The list Bicycle offers

    /// Bicycle owns the list (`GET /v1/audio/voices`); the last good list is cached on disk, else the built-in nine.
    public static var offered: [BicycleCloudVoice] {
        let cached = Catalogue.shared.voices()
        guard !cached.isEmpty else { return all }
        // The nine stay resolvable even if a server forgot one.
        let missing = all.filter { builtIn in !cached.contains { $0.id == builtIn.id } }
        return cached + missing
    }

    /// An empty list is ignored.
    public static func remember(_ voices: [(id: String, name: String, expressive: Bool)]) {
        let listed = voices.compactMap { entry -> BicycleCloudVoice? in
            let id = entry.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !id.isEmpty else { return nil }
            if let builtIn = all.first(where: { $0.id == id }) {
                return BicycleCloudVoice(id: builtIn.id, displayName: builtIn.displayName,
                                         selfHostedID: builtIn.selfHostedID, cloudID: builtIn.cloudID,
                                         expressive: entry.expressive)
            }
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return BicycleCloudVoice(id: id, displayName: name.isEmpty ? id.capitalized : name,
                                     selfHostedID: id, cloudID: id, expressive: entry.expressive)
        }
        guard !listed.isEmpty else { return }
        Catalogue.shared.store(listed)
    }

    /// Debug seam for the scenario runner: `Base` cannot read `SupportDirectories`.
    nonisolated(unsafe) public static var catalogueDirectoryOverride: URL?

    public static var catalogueURL: URL {
        (catalogueDirectoryOverride ?? URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".canvas-mac", isDirectory: true))
            .appendingPathComponent("bicycle-cloud-voices.json")
    }

    private struct Entry: Codable {
        let id: String
        let name: String
        /// Absent in older files: not expressive.
        let expressive: Bool?
    }

    private final class Catalogue: @unchecked Sendable {
        static let shared = Catalogue()
        private let lock = Lock()
        private var loaded: [BicycleCloudVoice]?

        func voices() -> [BicycleCloudVoice] {
            lock.withLock { voicesLocked() }
        }

        private func voicesLocked() -> [BicycleCloudVoice] {
            if let loaded { return loaded }
            let read = (try? Data(contentsOf: BicycleCloudVoice.catalogueURL))
                .flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
            let voices = read.map { entry in
                let builtIn = BicycleCloudVoice.all.first { $0.id == entry.id }
                return BicycleCloudVoice(id: entry.id, displayName: builtIn?.displayName ?? entry.name,
                                         selfHostedID: builtIn?.selfHostedID ?? entry.id,
                                         cloudID: builtIn?.cloudID ?? entry.id,
                                         expressive: entry.expressive ?? false)
            }
            loaded = voices
            return voices
        }

        func store(_ voices: [BicycleCloudVoice]) {
            lock.withLock { storeLocked(voices) }
        }

        private func storeLocked(_ voices: [BicycleCloudVoice]) {
            loaded = voices
            let entries = voices.map { Entry(id: $0.id, name: $0.displayName, expressive: $0.expressive) }
            guard let data = try? JSONEncoder().encode(entries) else { return }
            let url = BicycleCloudVoice.catalogueURL
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomicWhereSupported)
        }
    }
}
