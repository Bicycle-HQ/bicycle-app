import Base
import Runtime
import Foundation
import Synchronization

/// Builds the PR change map in the background: host API, git fetch and diff, call graph, layout. No model is asked anything.
public final class ChangeMapBuilder: ChangeMapBuilding {
    static let processLabel = "change-map"

    /// Two maps of one repo would move its one worktree under each other, so the second waits.
    private static let busy = Mutex<Set<String>>([])

    public init() {}

    public func buildMap(for pr: PullRequestRef, cwd: String?) async -> Result<ChangeMap, ChangeMapFailure> {
        let started = ContinuousClock.now
        let key = "\(pr.domain)/\(pr.owner)/\(pr.repo)".lowercased()
        while !Self.busy.withLock({ $0.insert(key).inserted }) {
            try? await Task.sleep(for: .milliseconds(250))
        }
        defer { _ = Self.busy.withLock { $0.remove(key) } }
        Trace.line("change-map: building \(pr.shortName)")

        // A local change has no host: its diff and its code are both in its own checkout.
        if pr.host == .local {
            guard let folder = pr.localPath else {
                return .failure(ChangeMapFailure(PullRequestHosts.localFolderUnknown))
            }
            return await mapPrepared(pr, title: pr.repo, started: started) { ChangeMapRepository.prepareLocal(folder: folder) }
        }

        let resolveStarted = ContinuousClock.now
        let resolved: ResolvedPullRequest
        switch await PullRequestHosts.resolve(pr) {
        case let .failure(failure):
            Trace.line("change-map: \(pr.shortName) failed: \(failure.reason)")
            return .failure(failure)
        case let .success(found):
            resolved = found
        }
        Trace.line("change-map: resolved \(pr.shortName) in \(Self.seconds(since: resolveStarted))")

        let token = pr.host == .github ? await OffPool.run({ PullRequestHosts.githubToken() }) : nil
        return await mapPrepared(pr, title: resolved.title, started: started) {
            ChangeMapRepository.prepare(pr, resolved, cwd: cwd, token: token)
        }
    }

    /// Diff, call graph and layout: the same for a hosted PR and a local change once the code is on disk.
    private func mapPrepared(_ pr: PullRequestRef, title found: String, started: ContinuousClock.Instant,
                             prepare: @escaping @Sendable () -> Result<PreparedChange, ChangeMapFailure>)
        async -> Result<ChangeMap, ChangeMapFailure> {
        guard let binary = ChangeMapGraph.binary() else {
            Trace.line("change-map: no entire-graph binary")
            return .failure(ChangeMapFailure("I couldn't find the code graph tool, so I can't map that PR."))
        }
        let result: Result<ChangeMap, ChangeMapFailure> = await OffPool.run {
            let prepared: PreparedChange
            switch prepare() {
            case let .failure(failure): return .failure(failure)
            case let .success(change): prepared = change
            }
            let files = ChangeMapLayout.parseDiff(prepared.diff)
            guard !files.isEmpty else {
                return .failure(ChangeMapFailure("That PR has no changes I can map."))
            }
            let graph = ChangeMapGraph.build(binary: binary, worktree: prepared.worktree,
                                             changed: files.flatMap { [$0.path, $0.oldPath].compactMap { $0 } })
            let layoutStarted = ContinuousClock.now
            let title = found.isEmpty ? pr.shortName : found
            let layout = ChangeMapLayout.layout(prName: pr.shortName, title: title, files: files,
                                                graph: graph, worktree: prepared.worktree)
            Trace.line("change-map: laid out \(layout.cards.count) cards in \(Self.seconds(since: layoutStarted))")
            let document = graph.partial ? ChangeMapLayout.markingPartial(layout.document) : layout.document
            return .success(ChangeMap(title: "\(pr.shortName) · \(title)", document: document,
                                      cards: layout.cards, worktree: prepared.worktree, partial: graph.partial,
                                      diff: prepared.diff))
        }
        switch result {
        case let .success(map):
            Trace.line("change-map: \(pr.shortName) built, \(map.cards.count) cards"
                + "\(map.partial ? ", partial" : "") in \(Self.seconds(since: started))")
        case let .failure(failure):
            Trace.line("change-map: \(pr.shortName) failed: \(failure.reason)")
        }
        return result
    }

    // MARK: - Stage A on paste

    public func quickMap(for pr: PullRequestRef) async -> Result<ChangeMap, ChangeMapFailure> {
        let started = ContinuousClock.now
        guard let found = await PullRequestHosts.quickDiff(pr) else {
            return .failure(ChangeMapFailure("The host gave no file list for that PR."))
        }
        let files = ChangeMapLayout.parseDiff(found.diff)
        guard !files.isEmpty else { return .failure(ChangeMapFailure("That PR has no changes I can map.")) }
        let title = found.title.isEmpty ? pr.shortName : found.title
        let layout = ChangeMapLayout.layout(prName: pr.shortName, title: title, files: files,
                                            graph: CallGraph(), worktree: "")
        Trace.line("change-map: quick map \(pr.shortName) \(layout.cards.count) cards in \(Self.seconds(since: started))")
        return .success(ChangeMap(title: "\(pr.shortName) · \(title)", document: layout.document,
                                  cards: layout.cards, worktree: "", partial: true, diff: found.diff))
    }

    public func hasLocalCode(for pr: PullRequestRef, cwd: String?) async -> Bool {
        await OffPool.run { ChangeMapRepository.hasLocalCode(pr, cwd: cwd) }
    }

    // MARK: - Size

    /// A failed fetch is not retried for `retryAfter`, so a refusing host does not cost every turn a wait.
    private struct SizeCache {
        var running: [String: Task<PullRequestSize?, Never>] = [:]
        var known: [String: PullRequestSize] = [:]
        var failed: [String: Date] = [:]
    }
    static let retryAfter: TimeInterval = 300
    private static let sizes = Mutex(SizeCache())

    public func pullRequestSize(_ pr: PullRequestRef, waitingAtMost limit: Duration) async -> PullRequestSize? {
        let key = "\(pr.domain)/\(pr.owner)/\(pr.repo)#\(pr.number)".lowercased()
        let (known, task): (PullRequestSize?, Task<PullRequestSize?, Never>?) = Self.sizes.withLock { cache in
            if let known = cache.known[key] { return (known, nil) }
            if let running = cache.running[key] { return (nil, running) }
            if let failed = cache.failed[key], Date().timeIntervalSince(failed) < Self.retryAfter { return (nil, nil) }
            let started = ContinuousClock.now
            let task = Task<PullRequestSize?, Never> {
                let size = await PullRequestHosts.size(pr)
                Trace.line("change-map: size \(pr.shortName) \(size?.described ?? "unknown") "
                           + "in \(Self.seconds(since: started))")
                Self.sizes.withLock { cache in
                    cache.running[key] = nil
                    if let size { cache.known[key] = size } else { cache.failed[key] = Date() }
                }
                return size
            }
            cache.running[key] = task
            return (nil, task)
        }
        if let known { return known }
        guard let task, limit > .zero else { return nil }
        let once = ResumeOnce()
        return await withCheckedContinuation { continuation in
            Task {
                let size = await task.value
                if once.claim() { continuation.resume(returning: size) }
            }
            Task {
                try? await Task.sleep(for: limit)
                if once.claim() { continuation.resume(returning: nil) }
            }
        }
    }

    // MARK: - Content

    public func pullRequestContent(_ pr: PullRequestRef) async -> PastedContent {
        let started = ContinuousClock.now
        let content = await PullRequestHosts.content(pr)
        Trace.line("paste content: pull request \(pr.shortName) \(content.traceName) "
                   + "chars=\(content.characters) in \(Self.seconds(since: started))"
                   + (content.unreadableReason.map { " reason=\($0)" } ?? ""))
        return content
    }

    static func seconds(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        let value = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return String(format: "%.1fs", value)
    }
}

/// Lets the first of two racers resume a continuation.
private final class ResumeOnce: Sendable {
    private let taken = Mutex(false)
    func claim() -> Bool {
        taken.withLock { taken in
            defer { taken = true }
            return !taken
        }
    }
}
