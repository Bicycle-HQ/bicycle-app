import Foundation
import Base
import Runtime

/// Copies defaults, WebKit and HTTPStorages state from `com.canvas.CanvasMac` once; never moves or overwrites. Keychain, caches and TCC permissions are not carried.
enum LegacyBundleMigration {
    static let legacyIdentifier = LaunchGuard.legacyBundleIdentifier
    static let markerKey = "migratedFromBundleIdentifier"

    /// Call first, before anything reads a default or opens a web view.
    static func run() {
        guard let current = Bundle.main.bundleIdentifier, current != legacyIdentifier else { return }
        migrateDefaults(to: current)
        let library = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
        for (folder, suffix) in [("WebKit", ""), ("HTTPStorages", ""), ("HTTPStorages", ".binarycookies")] {
            let parent = library.appendingPathComponent(folder, isDirectory: true)
            copyIfAbsent(from: parent.appendingPathComponent(legacyIdentifier + suffix),
                         to: parent.appendingPathComponent(current + suffix))
        }
    }

    private static func migrateDefaults(to current: String) {
        let defaults = UserDefaults.standard
        let existing = defaults.persistentDomain(forName: current) ?? [:]
        guard existing.isEmpty,
              var old = defaults.persistentDomain(forName: legacyIdentifier), !old.isEmpty else { return }
        old[markerKey] = legacyIdentifier
        defaults.setPersistentDomain(old, forName: current)
        Trace.line("migration: copied \(old.count - 1) defaults from \(legacyIdentifier) to \(current)")
    }

    private static func copyIfAbsent(from source: URL, to destination: URL) {
        let files = FileManager.default
        guard files.fileExists(atPath: source.path), !files.fileExists(atPath: destination.path) else { return }
        do {
            try files.copyItem(at: source, to: destination)
            Trace.line("migration: copied \(source.path) to \(destination.lastPathComponent)")
        } catch {
            Trace.line("migration: could not copy \(source.path) — \(error.localizedDescription)")
        }
    }
}
