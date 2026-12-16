import Foundation

/// CoreML writes MPSGraph packages lazily after load, so a run killed in that window leaves a
/// half-written cache that crashes the next launch. A marker missing `markSettled()` means the
/// previous run died early; its cache is renamed aside, never deleted.
public struct LaunchGuard: Sendable {

    public enum Outcome: Sendable, Equatable {
        case clean
        case movedAside(URL)
    }

    public static let markerName = "canvas-launch-in-progress"
    public static let cacheDirectoryName = "com.apple.e5rt.e5bundlecache"

    /// Observed failures were within about a minute of the load.
    public static let settleDelay: TimeInterval = 90

    public static let brokenDirectoriesKept = 2

    private let cachesDirectory: URL
    private let now: @Sendable () -> Date
    private var fileManager: FileManager { .default }

    /// A cache moved aside without a trace would look like an unexplained slow launch.
    public var trace: (@Sendable (String) -> Void)?

    public init(cachesDirectory: URL, now: @escaping @Sendable () -> Date = Date.init) {
        self.cachesDirectory = cachesDirectory
        self.now = now
    }

    public static let legacyBundleIdentifier = "com.canvas.CanvasMac"

    /// CoreML names the cache folder after the running app's bundle identifier.
    public static func defaultCachesDirectory(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? legacyBundleIdentifier
    ) -> URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent(bundleIdentifier, isDirectory: true)
    }

    private var markerURL: URL { cachesDirectory.appendingPathComponent(Self.markerName) }
    private var cacheURL: URL { cachesDirectory.appendingPathComponent(Self.cacheDirectoryName, isDirectory: true) }

    /// Call FIRST, before anything can load a model.
    @discardableResult
    public func beginLaunch() -> Outcome {
        let died = fileManager.fileExists(atPath: markerURL.path)
        var outcome = Outcome.clean
        if died {
            outcome = moveCacheAside()
            pruneBrokenDirectories()
        }
        writeMarker()
        return outcome
    }

    public func markSettled() {
        try? fileManager.removeItem(at: markerURL)
    }

    // MARK: - Private

    private func writeMarker() {
        try? fileManager.createDirectory(at: cachesDirectory, withIntermediateDirectories: true)
        // Nothing reads it back: its existence is the signal.
        let stamp = ISO8601DateFormatter().string(from: now())
        try? Data(stamp.utf8).write(to: markerURL, options: .atomic)
    }

    private func moveCacheAside() -> Outcome {
        guard fileManager.fileExists(atPath: cacheURL.path) else {
            // No cache behind the marker: nothing to repair.
            return .clean
        }
        guard let destination = availableBrokenURL() else { return .clean }
        do {
            try fileManager.moveItem(at: cacheURL, to: destination)
        } catch {
            trace?("launch guard: could not move the model cache aside — \(error.localizedDescription)")
            return .clean
        }
        trace?("launch guard: previous run died before the model cache settled; moved it aside "
             + "as \(destination.lastPathComponent)")
        return .movedAside(destination)
    }

    /// Epoch seconds so names sort chronologically for pruning.
    private func availableBrokenURL() -> URL? {
        let base = Self.cacheDirectoryName + ".broken-\(Int(now().timeIntervalSince1970))"
        for suffix in 0...99 {
            let name = suffix == 0 ? base : "\(base)-\(suffix)"
            let candidate = cachesDirectory.appendingPathComponent(name, isDirectory: true)
            if !fileManager.fileExists(atPath: candidate.path) { return candidate }
        }
        return nil
    }

    private func pruneBrokenDirectories() {
        let prefix = Self.cacheDirectoryName + ".broken-"
        let all = ((try? fileManager.contentsOfDirectory(atPath: cachesDirectory.path)) ?? [])
            .filter { $0.hasPrefix(prefix) }
            .sorted(by: >)   // newest first; see `availableBrokenURL`
        guard all.count > Self.brokenDirectoriesKept else { return }
        for name in all.dropFirst(Self.brokenDirectoriesKept) {
            try? fileManager.removeItem(at: cachesDirectory.appendingPathComponent(name, isDirectory: true))
            trace?("launch guard: deleted an old moved-aside model cache, \(name)")
        }
    }
}
