import Foundation
import Testing
@testable import Runtime

// Twice on 2026-08-30 the app died at launch inside CoreML:
//
//   MPSGraphComputePackage.mm:635 failed assertion 'Failed to open resource file'
//   cannot open input file '…/Library/Caches/com.canvas.CanvasMac/
//     com.apple.e5rt.e5bundlecache/…/model_0.mpsgraph'
//
// Both times the cause was the same: that cache was left half-written when a
// previous run was killed or quit within about a minute of the models
// loading — CoreML writes the specialised MPSGraph packages lazily AFTER the
// load reports success. Both times moving the directory aside fixed it.
//
// So the fix is a marker file: written at launch, deleted once the run has
// been up long enough for the lazy writes to have finished. Finding one
// already there means the previous run did not get that far, and its cache
// is not to be trusted.
//
// Pure and injectable — paths and clock both — so the whole thing is tested
// against a temp directory and never against the real one.

/// The trace sink is `@Sendable`, so the collector is a class rather than a
/// captured `var`.
private final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    func append(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
}

@Suite("LaunchGuard")
struct LaunchGuardTests {

    private func scratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("launch-guard-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func names(in dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func guardOver(_ dir: URL, at date: Date = Date(timeIntervalSince1970: 1_000_000)) -> LaunchGuard {
        LaunchGuard(cachesDirectory: dir, now: { date })
    }

    // MARK: - The clean case

    @Test("a first launch moves nothing and leaves a marker behind")
    func cleanLaunch() throws {
        let dir = try scratch()
        let cache = dir.appendingPathComponent(LaunchGuard.cacheDirectoryName, isDirectory: true)
        try makeDirectory(cache)

        #expect(guardOver(dir).beginLaunch() == .clean)
        #expect(FileManager.default.fileExists(atPath: cache.path), "an untouched cache is the fast path")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(LaunchGuard.markerName).path))
    }

    @Test("a launch that settles leaves no marker for the next one to find")
    func settledLaunchLeavesNothing() throws {
        let dir = try scratch()
        let sentry = guardOver(dir)
        _ = sentry.beginLaunch()
        sentry.markSettled()
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent(LaunchGuard.markerName).path))

        // And so the launch after it is clean.
        #expect(guardOver(dir).beginLaunch() == .clean)
    }

    @Test("a cache directory that does not exist yet is not a problem to solve")
    func noCacheYet() throws {
        let dir = try scratch()
        _ = guardOver(dir).beginLaunch()
        #expect(guardOver(dir).beginLaunch() == .clean,
                "a marker with nothing to move aside is not a crash waiting to happen")
    }

    // MARK: - The case it exists for

    @Test("a marker left by a run that died moves the model cache aside, renamed and never deleted")
    func staleMarkerMovesTheCache() throws {
        let dir = try scratch()
        let cache = dir.appendingPathComponent(LaunchGuard.cacheDirectoryName, isDirectory: true)
        try makeDirectory(cache)
        try "package".write(to: cache.appendingPathComponent("model_0.mpsgraph"), atomically: true, encoding: .utf8)

        _ = guardOver(dir).beginLaunch()          // ← this run dies before settling

        let traced = TraceBox()
        var sentry = guardOver(dir, at: Date(timeIntervalSince1970: 2_000_000))
        sentry.trace = { traced.append($0) }
        let outcome = sentry.beginLaunch()

        guard case let .movedAside(moved) = outcome else {
            Issue.record("expected the cache to be moved aside, got \(outcome)"); return
        }
        #expect(!FileManager.default.fileExists(atPath: cache.path), "the bad cache must not be read again")
        #expect(FileManager.default.fileExists(atPath: moved.appendingPathComponent("model_0.mpsgraph").path),
                "renamed, never deleted — it is evidence until it is old")
        #expect(moved.lastPathComponent.hasPrefix(LaunchGuard.cacheDirectoryName + ".broken-"))
        #expect(traced.lines.contains { $0.contains("previous run died before the model cache settled") })

        // The marker is refreshed rather than left stale, so this launch is
        // itself guarded — dying again must be detected again.
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(LaunchGuard.markerName).path))
    }

    /// They are caches. CoreML rebuilds them; the only reason to keep any is
    /// so a person can look at the one that just broke.
    @Test("only the two newest broken caches are kept — the older ones are caches, and go")
    func oldBrokenDirectoriesArePruned() throws {
        let dir = try scratch()
        for stamp in ["100", "200", "300"] {
            try makeDirectory(dir.appendingPathComponent("\(LaunchGuard.cacheDirectoryName).broken-\(stamp)",
                                                        isDirectory: true))
        }
        try makeDirectory(dir.appendingPathComponent(LaunchGuard.cacheDirectoryName, isDirectory: true))

        _ = guardOver(dir).beginLaunch()
        _ = guardOver(dir, at: Date(timeIntervalSince1970: 2_000_000)).beginLaunch()

        let broken = names(in: dir).filter { $0.contains(".broken-") }
        #expect(broken.count == LaunchGuard.brokenDirectoriesKept, "kept: \(broken)")
        #expect(broken.contains { $0.hasSuffix(".broken-300") }, "the newest of the old ones survives")
        #expect(!broken.contains { $0.hasSuffix(".broken-100") })
    }

    @Test("two failures within the same second do not collide on one name")
    func sameSecondDoesNotCollide() throws {
        let dir = try scratch()
        let frozen = Date(timeIntervalSince1970: 1_700_000_000)
        for _ in 0..<2 {
            try makeDirectory(dir.appendingPathComponent(LaunchGuard.cacheDirectoryName, isDirectory: true))
            _ = LaunchGuard(cachesDirectory: dir, now: { frozen }).beginLaunch()
            _ = LaunchGuard(cachesDirectory: dir, now: { frozen }).beginLaunch()
        }
        // Two moves, two directories — a collision would have thrown one away.
        #expect(names(in: dir).filter { $0.contains(".broken-") }.count == LaunchGuard.brokenDirectoriesKept)
    }

    @Test("the settle delay is long enough to cover CoreML's lazy writes")
    func settleDelay() {
        #expect(LaunchGuard.settleDelay == 90)
    }
}
