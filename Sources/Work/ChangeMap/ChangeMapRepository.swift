import Base
import Runtime
import Foundation

// Objects come from the board's clone of the PR's repo, else a cached blobless clone. Each repo has one sparse worktree (`<repo>-wt`) moved to each PR's head.

struct ChangeMapGitError: Error {
    let message: String
}

struct PreparedChange: Sendable {
    var worktree: String
    var diff: String
    var base: String
    var head: String
}

enum ChangeMapRepository {
    static let git = "/usr/bin/git"
    /// Clones and fetches pass `--progress`, so a slow download is not silence.
    static let idleTimeout: TimeInterval = 120
    static let minimumFreeBytes: Int64 = 2_000_000_000

    static var cacheRoot: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Canvas/change-map", isDirectory: true)
    }

    /// Blocking: run off the cooperative pool.
    static func prepare(_ pr: PullRequestRef, _ resolved: ResolvedPullRequest, cwd: String?,
                        token: String?) -> Result<PreparedChange, ChangeMapFailure> {
        let repoDir = cacheRoot.appendingPathComponent("\(pr.domain)/\(pr.owner)", isDirectory: true)
        let worktree = repoDir.appendingPathComponent("\(pr.repo)-wt").path
        var env: [String: String] = ["GIT_TERMINAL_PROMPT": "0"]
        if pr.host == .github, let token {
            // In the environment, not the arguments, so `ps` never shows it.
            let basic = Data("x-access-token:\(token)".utf8).base64EncodedString()
            env["GIT_CONFIG_COUNT"] = "1"
            env["GIT_CONFIG_KEY_0"] = "http.https://\(pr.domain)/.extraheader"
            env["GIT_CONFIG_VALUE_0"] = "Authorization: Basic \(basic)"
        }
        do {
            var clock = ContinuousClock.now
            func lap(_ step: String) {
                Trace.line("change-map: \(step) in \(ChangeMapBuilder.seconds(since: clock))")
                clock = ContinuousClock.now
            }

            let store: String
            let blobless: Bool
            var resolved = resolved
            if let local = localClone(of: pr, cwd: cwd) {
                store = local.store
                blobless = false
                // The board's own remote: its credentials reach a private repo.
                if resolved.head.url == resolved.cloneURL { resolved.head.url = local.remote }
                if resolved.base.url == resolved.cloneURL { resolved.base.url = local.remote }
                resolved.cloneURL = local.remote
                Trace.line("change-map: using the board's clone \(local.store)")
            } else {
                let cached = repoDir.appendingPathComponent(pr.repo).path
                if !FileManager.default.fileExists(atPath: cached) {
                    if let free = freeBytes(at: cacheRoot), free < minimumFreeBytes {
                        return .failure(ChangeMapFailure("There isn't enough free disk space to download that repository."))
                    }
                    try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
                    try run(["clone", "--progress", "--bare", "--filter=blob:none", resolved.cloneURL, cached],
                            in: repoDir.path, env: env)
                    lap("cloned \(resolved.cloneURL)")
                }
                store = cached
                blobless = true
            }
            let filter = blobless ? ["--filter=blob:none"] : []

            let headRef = "refs/canvas/pr/\(pr.number)/head"
            try run(["fetch", "--progress", "--no-tags"] + filter
                    + [resolved.head.url, "+\(resolved.head.ref):\(headRef)"], in: store, env: env)
            let head = try revParse(headRef, in: store)
            let base: String
            if let sha = resolved.baseSHA, let found = try? revParse("\(sha)^{commit}", in: store) {
                base = found
            } else if let sha = resolved.baseSHA, sha.count == 40,
                      (try? run(["fetch", "--progress", "--no-tags"] + filter + [resolved.cloneURL, sha],
                                in: store, env: env)) != nil {
                base = try revParse("\(sha)^{commit}", in: store)
            } else {
                let baseRef = "refs/canvas/pr/\(pr.number)/base"
                try run(["fetch", "--progress", "--no-tags"] + filter
                        + [resolved.base.url, "+\(resolved.base.ref):\(baseRef)"], in: store, env: env)
                // Bitbucket names the destination commit by a short hash.
                let named = resolved.baseSHA.flatMap { try? revParse("\($0)^{commit}", in: store) }
                base = try named ?? revParse(baseRef, in: store)
            }
            lap("fetched head \(head.prefix(10)) and base \(base.prefix(10))")

            let mergeBase = (try? run(["merge-base", base, head], in: store, env: env))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? base
            let diff = try run(["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff",
                                "-M", "-U3", mergeBase, head], in: store, env: env)
            lap("diffed \(mergeBase.prefix(10))..\(head.prefix(10)), \(diff.utf8.count) bytes")

            let folders = changedFolders(in: diff)
            try moveWorktree(worktree, store: store, to: head, folders: folders, env: env)
            lap("worktree at \(head.prefix(10)), \(folders.count) folders")
            return .success(PreparedChange(worktree: worktree, diff: diff, base: mergeBase, head: head))
        } catch let error as ChangeMapGitError {
            Trace.line("change-map: git failed: \(error.message)")
            return .failure(ChangeMapFailure("I couldn't download that PR's code."))
        } catch {
            Trace.line("change-map: git failed: \(error.localizedDescription)")
            return .failure(ChangeMapFailure("I couldn't download that PR's code."))
        }
    }

    // MARK: - Worktree

    private static func moveWorktree(_ worktree: String, store: String, to head: String,
                                     folders: [String], env: [String: String]) throws {
        let fm = FileManager.default
        let storeCommon = try commonDir(of: store)
        if fm.fileExists(atPath: worktree), (try? commonDir(of: worktree)) != storeCommon {
            // It belongs to another store (the board's clone, then the cache).
            try? fm.removeItem(atPath: worktree)
            _ = try? run(["worktree", "prune"], in: store, env: env)
        }
        let sparse = ["sparse-checkout", "set", "--cone", "--"] + folders
        if fm.fileExists(atPath: worktree) {
            // Move first, then widen: the new folders are fetched once.
            try run(["reset", "-q", "--hard", head], in: worktree, env: env)
            try run(sparse, in: worktree, env: env)
        } else {
            _ = try? run(["worktree", "prune"], in: store, env: env)
            try run(["worktree", "add", "--detach", "--no-checkout", worktree, head], in: store, env: env)
            try run(sparse, in: worktree, env: env)
            try run(["reset", "-q", "--hard", head], in: worktree, env: env)
        }
    }

    /// Root files need no folder: the cone always holds them.
    static func changedFolders(in diff: String) -> [String] {
        var folders: [String] = []
        for file in ChangeMapLayout.parseDiff(diff) {
            for path in [file.path, file.oldPath].compactMap({ $0 }) {
                let folder = (path as NSString).deletingLastPathComponent
                if !folder.isEmpty, !folders.contains(folder) { folders.append(folder) }
            }
        }
        return folders
    }

    // MARK: - The board's clone

    /// Only then does the map on paste run the git and graph step. Blocking.
    static func hasLocalCode(_ pr: PullRequestRef, cwd: String?) -> Bool {
        if localClone(of: pr, cwd: cwd) != nil { return true }
        let cached = cacheRoot.appendingPathComponent("\(pr.domain)/\(pr.owner)/\(pr.repo)").path
        return FileManager.default.fileExists(atPath: cached)
    }

    private static func localClone(of pr: PullRequestRef, cwd: String?) -> (store: String, remote: String)? {
        guard let cwd, !cwd.isEmpty,
              let top = try? run(["rev-parse", "--show-toplevel"], in: cwd, env: [:])
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let remotes = try? run(["remote", "-v"], in: top, env: [:])
        else { return nil }
        let wanted = "\(pr.domain)/\(pr.owner)/\(pr.repo)".lowercased()
        for line in remotes.split(separator: "\n") {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2, normalizedRemote(String(fields[1])) == wanted else { continue }
            return (top, String(fields[1]))
        }
        return nil
    }

    static func normalizedRemote(_ url: String) -> String {
        PullRequestRef.normalizedRemote(url)
    }

    // MARK: - A local change

    /// A local change is mapped in its own checkout: no clone, no fetch, nothing moved.
    /// The diff runs from the nearest base branch's merge-base to the working tree, so commits and edits both show.
    static func prepareLocal(folder: String) -> Result<PreparedChange, ChangeMapFailure> {
        guard FileManager.default.fileExists(atPath: folder) else {
            return .failure(ChangeMapFailure("The folder for that change is gone, so I can't map it."))
        }
        do {
            let head = try run(["rev-parse", "HEAD"], in: folder, env: localEnv)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let base = localBase(folder: folder) ?? head
            let diff = try run(["-c", "core.quotePath=false", "diff", "--no-color", "--no-ext-diff", base],
                               in: folder, env: localEnv)
            Trace.line("change-map: local diff \(folder) base=\(base.prefix(10)) \(diff.utf8.count) bytes")
            return .success(PreparedChange(worktree: folder, diff: diff, base: base, head: head))
        } catch {
            Trace.line("change-map: local git failed: \((error as? ChangeMapGitError)?.message ?? error.localizedDescription)")
            return .failure(ChangeMapFailure("I couldn't read the changes in that folder with git."))
        }
    }

    /// From `git diff --shortstat` against the local change's base; nil when git cannot say.
    static func localSize(folder: String) -> PullRequestSize? {
        guard let base = localBase(folder: folder),
              let stat = try? run(["diff", "--shortstat", base], in: folder, env: localEnv) else { return nil }
        func count(_ word: String) -> Int? {
            stat.range(of: #"(\d+) "# + word, options: .regularExpression)
                .flatMap { Int(stat[$0].split(separator: " ")[0]) }
        }
        return count("file").map { PullRequestSize(files: $0, additions: count("insertion") ?? 0, deletions: count("deletion") ?? 0) }
    }

    private static let localEnv = ["GIT_TERMINAL_PROMPT": "0"]

    /// The nearest base has the fewest commits between it and HEAD; a far one would map unrelated work.
    private static func localBase(folder: String) -> String? {
        var candidates = ["origin/develop", "develop", "origin/main", "main", "origin/master", "master"]
        if let remoteHead = try? run(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: folder, env: localEnv)
            .trimmingCharacters(in: .whitespacesAndNewlines), !remoteHead.isEmpty {
            candidates.insert(remoteHead, at: 0)
        }
        return candidates.compactMap { name -> (base: String, ahead: Int)? in
            guard let base = try? run(["merge-base", "HEAD", name], in: folder, env: localEnv)
                .trimmingCharacters(in: .whitespacesAndNewlines), !base.isEmpty,
                let count = try? run(["rev-list", "--count", "\(base)..HEAD"], in: folder, env: localEnv),
                let ahead = Int(count.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
            return (base, ahead)
        }.min { $0.ahead < $1.ahead }?.base
    }

    // MARK: - Running git

    @discardableResult
    static func run(_ args: [String], in directory: String, env: [String: String]) throws -> String {
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(binary: git, args: ["-C", directory] + args, idleTimeout: idleTimeout,
                                           readerGrace: 2, label: ChangeMapBuilder.processLabel,
                                           environmentOverrides: env)
        } catch {
            throw ChangeMapGitError(message: "git \(args.first ?? ""): \(error.localizedDescription)")
        }
        guard output.status == 0 else {
            let stderr = String(decoding: output.stderr, as: UTF8.self)
                .split(separator: "\n").filter { !$0.contains("%") }.joined(separator: "\n")
            throw ChangeMapGitError(message: "git \(args.first ?? "") exited \(output.status): \(stderr)")
        }
        return String(decoding: output.stdout, as: UTF8.self)
    }

    private static func revParse(_ name: String, in store: String) throws -> String {
        try run(["rev-parse", "--verify", "--quiet", name], in: store, env: [:])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func commonDir(of directory: String) throws -> String {
        let path = try run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: directory, env: [:])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    private static func freeBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path), probe.pathComponents.count > 1 {
            probe.deleteLastPathComponent()
        }
        return (try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }
}
