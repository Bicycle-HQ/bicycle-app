import Base
import CryptoKit
import Foundation
import Synchronization

/// Worktrees of one repository share `repoKey` (git's common dir); a non-git folder is keyed by itself.
public struct RepoIdentity: Sendable, Equatable {
    public let repoKey: String
    public let repoID: String
    public let worktreeKey: String?
    public let worktreeID: String?
    public let isGit: Bool
    public let originURL: String?
    public let defaultBranchRef: String?

    static let git = "/usr/bin/git"

    /// The sidebar groups boards by this key too (`BoardFolders`).
    public static func folderKey(_ folder: String) -> String {
        URL(fileURLWithPath: folder).standardizedFileURL.resolvingSymlinksInPath().path
    }

    public static func shortHash(_ key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).description
    }

    /// Cached because launch resolves the same folders hundreds of times and each miss costs six git processes.
    public static func resolve(folder: String) -> RepoIdentity {
        let folderKey = folderKey(folder)
        let stamp = IdentityCache.stamp(folderKey)
        if let hit = IdentityCache.lookup(folderKey, stamp: stamp) { return hit }
        let identity = resolveUncached(folderKey: folderKey)
        // A repository with no commit gets its first commit without touching `.git/HEAD`, so its fallback is not cached.
        if identity.isGit || !stamp.hasGitEntry { IdentityCache.store(identity, for: folderKey, stamp: stamp) }
        return identity
    }

    private static func resolveUncached(folderKey: String) -> RepoIdentity {
        let fallback = RepoIdentity(repoKey: folderKey, repoID: shortHash(folderKey), worktreeKey: nil,
                                    worktreeID: nil, isGit: false, originURL: nil, defaultBranchRef: nil)
        guard gitIsUsable(),
              run(["-C", folderKey, "rev-parse", "--verify", "-q", "HEAD"]) != nil,
              let common = run(["-C", folderKey, "rev-parse", "--path-format=absolute", "--git-common-dir"]),
              let gitDir = run(["-C", folderKey, "rev-parse", "--path-format=absolute", "--git-dir"])
        else { return fallback }
        let repoKey = Self.folderKey(common)
        let worktreeKey = Self.folderKey(gitDir)
        let origin = run(["-C", folderKey, "config", "--get", "remote.origin.url"])
        return RepoIdentity(repoKey: repoKey, repoID: shortHash(repoKey), worktreeKey: worktreeKey,
                            worktreeID: shortHash(worktreeKey), isGit: true, originURL: origin,
                            defaultBranchRef: defaultBranch(commonDir: repoKey))
    }

    /// `refs/remotes/origin/HEAD`'s target, else `main`, else `master`, else the main checkout's HEAD.
    static func defaultBranch(commonDir: String) -> String? {
        let base = ["--git-dir=\(commonDir)"]
        if let target = run(base + ["symbolic-ref", "-q", "refs/remotes/origin/HEAD"]) { return target }
        for ref in ["refs/heads/main", "refs/heads/master"]
        where run(base + ["show-ref", "--verify", "-q", ref]) != nil {
            return ref
        }
        return run(base + ["symbolic-ref", "-q", "HEAD"])
    }

    /// Checks `xcode-select -p` first so `/usr/bin/git` never opens the Command Line Tools prompt; a "no" is rechecked after a minute.
    static func gitIsUsable() -> Bool {
        let now = Date()
        if let known = gitUsable.withLock({ $0 }), known.usable || now.timeIntervalSince(known.at) < 60 {
            return known.usable
        }
        let usable = checkGitUsable()
        gitUsable.withLock { $0 = (usable, now) }
        return usable
    }

    private static let gitUsable = Mutex<(usable: Bool, at: Date)?>(nil)

    private static func checkGitUsable() -> Bool {
        let select = capture("/usr/bin/xcode-select", ["-p"])
        guard let developer = select, !developer.isEmpty,
              FileManager.default.fileExists(atPath: developer) else { return false }
        return capture(git, ["--version"]) != nil
    }

    private static func run(_ arguments: [String]) -> String? {
        capture(git, arguments)
    }

    private static func capture(_ binary: String, _ arguments: [String]) -> String? {
        let (status, data) = launch(binary, arguments)
        guard status == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func launch(_ binary: String, _ arguments: [String]) -> (Int32, Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = arguments
        let args = arguments
        SpawnLog.note(label: "repo-identity", binary: binary, args: args,
                      directory: args.firstIndex(of: "-C").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil })
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return (-1, Data()) }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }
}

/// Kept 30 s or until `.git` or HEAD changes; at most 256 folders.
enum IdentityCache {
    struct Stamp: Equatable {
        var gitEntry: Date?
        var head: Date?
        var hasGitEntry: Bool { gitEntry != nil }
    }

    private struct Entry {
        let identity: RepoIdentity
        let stamp: Stamp
        let at: Date
    }

    static let lifetime: TimeInterval = 30
    static let capacity = 256
    private static let entries = Mutex<[String: Entry]>([:])

    /// A folder inside a repository has neither and relies on the lifetime.
    static func stamp(_ folderKey: String) -> Stamp {
        let fm = FileManager.default
        let dotGit = folderKey + "/.git"
        guard let attributes = try? fm.attributesOfItem(atPath: dotGit) else { return Stamp() }
        var stamp = Stamp(gitEntry: attributes[.modificationDate] as? Date)
        var gitDir = dotGit
        if attributes[.type] as? FileAttributeType == .typeRegular,
           let text = try? String(contentsOfFile: dotGit, encoding: .utf8),
           let line = text.split(separator: "\n").first(where: { $0.hasPrefix("gitdir:") }) {
            let path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            gitDir = path.hasPrefix("/") ? path : folderKey + "/" + path
        }
        stamp.head = (try? fm.attributesOfItem(atPath: gitDir + "/HEAD"))?[.modificationDate] as? Date
        return stamp
    }

    static func lookup(_ folderKey: String, stamp: Stamp, now: Date = Date()) -> RepoIdentity? {
        entries.withLock { entries in
            guard let entry = entries[folderKey] else { return nil }
            guard entry.stamp == stamp, now.timeIntervalSince(entry.at) < lifetime else {
                entries[folderKey] = nil
                return nil
            }
            return entry.identity
        }
    }

    static func store(_ identity: RepoIdentity, for folderKey: String, stamp: Stamp, now: Date = Date()) {
        entries.withLock { entries in
            if entries.count >= capacity, entries[folderKey] == nil {
                entries = entries.filter { now.timeIntervalSince($0.value.at) < lifetime }
                if entries.count >= capacity,
                   let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key {
                    entries[oldest] = nil
                }
            }
            entries[folderKey] = Entry(identity: identity, stamp: stamp, at: now)
        }
    }
}
