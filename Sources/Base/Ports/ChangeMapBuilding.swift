import Foundation
import Synchronization

// The PR change map's port; `ChangeMapBuilder` (Work) implements it.

/// A pull request (GitHub, Bitbucket) or merge request (GitLab) named by a link.
public struct PullRequestRef: Sendable, Equatable, Hashable, Codable {
    public enum Host: String, Sendable, Equatable, Hashable, Codable {
        case github, gitlab, bitbucket
        /// A change in a local checkout: no host, the diff comes from git.
        case local
    }

    /// The raw value is the name a skill pack prompt reads.
    public enum SubjectKind: String, Sendable, Equatable, Hashable, Codable {
        case pullRequest = "pull request"
        case localChange = "local change"
        case commit
        case branch
    }

    public var host: Host
    /// The web host, e.g. "github.com" or a self-hosted GitLab's name.
    public var domain: String
    /// The owner, workspace, or GitLab group path ("group/subgroup").
    public var owner: String
    public var repo: String
    public var number: Int
    public var url: String
    public var kind: SubjectKind = .pullRequest

    public init(host: Host, domain: String, owner: String, repo: String, number: Int, url: String) {
        self.host = host
        self.domain = domain
        self.owner = owner
        self.repo = repo
        self.number = number
        self.url = url
    }

    public var promptValues: [String: String] {
        ["subject": shortName, "subject_kind": kind.rawValue, "url": url]
    }

    /// "grafana/grafana#107534": how the map's title names the PR.
    public var shortName: String { host == .local ? "\(owner)@\(repo)" : "\(owner)/\(repo)#\(number)" }

    /// The checkout a local change lives in, read back from the url `localChange` writes; nil for a hosted PR.
    public var localPath: String? {
        let prefix = "bicycle-change:", suffix = "@" + repo
        guard host == .local, url.hasPrefix(prefix), url.hasSuffix(suffix) else { return nil }
        let path = String(url.dropFirst(prefix.count).dropLast(suffix.count))
        return path.isEmpty ? nil : path
    }

    /// A later change on the same branch is the same subject at a new revision.
    public static func localChange(cwd: String, branch: String, kind: SubjectKind) -> PullRequestRef {
        let folder = URL(fileURLWithPath: cwd).lastPathComponent
        let branch = branch.isEmpty ? "HEAD" : branch
        var ref = PullRequestRef(host: .local, domain: "local", owner: folder, repo: branch,
                                 number: 0, url: "bicycle-change:\(cwd)@\(branch)")
        ref.kind = kind
        return ref
    }

    private static let sources: [(Host, String)] = [
        (.github, #"https?://(github\.com)/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull/([0-9]+)"#),
        (.gitlab, #"https?://([A-Za-z0-9.-]*gitlab[A-Za-z0-9.-]*)/((?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/-/merge_requests/([0-9]+)"#),
        (.bitbucket, #"https?://(bitbucket\.org)/([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)/pull-requests/([0-9]+)"#),
    ]

    private static let patterns: [(Host, NSRegularExpression)] = sources.compactMap { source in
        (try? NSRegularExpression(pattern: source.1)).map { (source.0, $0) }
    }

    /// Deterministic: no model decides whether a turn names a PR.
    public static func first(in text: String) -> PullRequestRef? {
        let whole = NSRange(text.startIndex..., in: text)
        var best: (location: Int, ref: PullRequestRef)?
        for (host, regex) in patterns {
            guard let match = regex.firstMatch(in: text, range: whole),
                  let all = Range(match.range, in: text),
                  let domain = Range(match.range(at: 1), in: text),
                  let owner = Range(match.range(at: 2), in: text),
                  let repo = Range(match.range(at: 3), in: text),
                  let number = Range(match.range(at: 4), in: text).flatMap({ Int(text[$0]) })
            else { continue }
            let ref = PullRequestRef(host: host, domain: String(text[domain]), owner: String(text[owner]),
                                     repo: String(text[repo]), number: number, url: String(text[all]))
            if best == nil || match.range.location < best!.location { best = (match.range.location, ref) }
        }
        return best?.ref
    }

    /// A PR number without a link ("PR 136", "merge request 12", "#136"); the repo comes from elsewhere.
    public static func bareNumber(in text: String) -> Int? {
        let whole = NSRange(text.startIndex..., in: text)
        guard let match = bareNumberPattern?.firstMatch(in: text, range: whole) else { return nil }
        for group in 1...2 {
            if let range = Range(match.range(at: group), in: text), let number = Int(text[range]) { return number }
        }
        return nil
    }

    private static let bareNumberPattern = try? NSRegularExpression(
        pattern: #"(?i)\b(?:pr|pull request|merge request|mr)\s*#?\s*([0-9]{1,7})\b|(?:^|\s)#([0-9]{1,7})\b"#)

    /// Nil for a host Canvas does not know.
    public static func on(remote: String, number: Int) -> PullRequestRef? {
        let parts = remote.split(separator: "/").map(String.init)
        guard parts.count >= 3, let repo = parts.last else { return nil }
        let domain = parts[0]
        let owner = parts.dropFirst().dropLast().joined(separator: "/")
        let lowered = domain.lowercased()
        if lowered == "github.com" {
            return PullRequestRef(host: .github, domain: domain, owner: owner, repo: repo, number: number,
                                  url: "https://\(domain)/\(owner)/\(repo)/pull/\(number)")
        }
        if lowered == "bitbucket.org" {
            return PullRequestRef(host: .bitbucket, domain: domain, owner: owner, repo: repo, number: number,
                                  url: "https://\(domain)/\(owner)/\(repo)/pull-requests/\(number)")
        }
        if lowered.contains("gitlab") {
            return PullRequestRef(host: .gitlab, domain: domain, owner: owner, repo: repo, number: number,
                                  url: "https://\(domain)/\(owner)/\(repo)/-/merge_requests/\(number)")
        }
        return nil
    }

    /// "github.com/owner/repo" for any of the usual remote URL spellings.
    public static func normalizedRemote(_ url: String) -> String {
        var rest = url
        if let scheme = rest.range(of: "://") { rest = String(rest[scheme.upperBound...]) }
        if let at = rest.firstIndex(of: "@"), rest[..<at].contains(where: { $0 == "/" }) == false {
            rest = String(rest[rest.index(after: at)...])
        }
        // scp-like `host:owner/repo`
        if let colon = rest.firstIndex(of: ":"), rest[..<colon].contains("/") == false {
            let after = rest[rest.index(after: colon)...]
            let port = after.prefix { $0.isNumber }
            rest = String(rest[..<colon]) + "/" + after.dropFirst(port.count).drop(while: { $0 == "/" })
        }
        if rest.hasSuffix("/") { rest.removeLast() }
        if rest.hasSuffix(".git") { rest.removeLast(4) }
        return rest.lowercased()
    }

    public func numbered(_ number: Int) -> PullRequestRef {
        PullRequestRef.on(remote: "\(domain)/\(owner)/\(repo)", number: number)
            ?? PullRequestRef(host: host, domain: domain, owner: owner, repo: repo, number: number, url: url)
    }
}

/// Jev reads it to judge whether the PR is small enough for a change map.
public struct PullRequestSize: Sendable, Equatable, Codable {
    public var files: Int
    /// Nil when the host does not say (GitLab gives a file count only).
    public var additions: Int?
    public var deletions: Int?

    public init(files: Int, additions: Int?, deletions: Int?) {
        self.files = files
        self.additions = additions
        self.deletions = deletions
    }

    /// "12 files changed, 340 lines added, 80 removed".
    public var described: String {
        var text = "\(files) file\(files == 1 ? "" : "s") changed"
        if let additions, let deletions { text += ", \(additions) lines added, \(deletions) removed" }
        return text
    }
}

public struct ChangeMapCard: Sendable, Equatable {
    /// Statement id, e.g. "c3"; the walk step's part.
    public var id: String
    public var function: String
    /// Relative to the repo root.
    public var path: String
    /// False for an unchanged function that connects two changed ones.
    public var changed: Bool
    /// From its `@@` line. Empty for an unchanged card.
    public var hunk: String
    /// First hunk line in the new file.
    public var line: Int

    public init(id: String, function: String, path: String, changed: Bool, hunk: String, line: Int) {
        self.id = id
        self.function = function
        self.path = path
        self.changed = changed
        self.hunk = hunk
        self.line = line
    }
}

public struct ChangeMap: Sendable, Equatable {
    public var title: String
    /// ChangeMap statements, one per line.
    public var document: String
    /// Walk order: the main function, then along the calls, then the rest by file.
    public var cards: [ChangeMapCard]
    public var worktree: String
    /// The time limit cut the graph short, or there are no call edges yet (stage A).
    public var partial: Bool
    /// For the code-change author. Empty when not kept.
    public var diff: String

    public init(title: String, document: String, cards: [ChangeMapCard], worktree: String, partial: Bool,
                diff: String = "") {
        self.title = title
        self.document = document
        self.cards = cards
        self.worktree = worktree
        self.partial = partial
        self.diff = diff
    }
}

public protocol ChangeMapBuilding: Sendable {
    /// The failure reason is spoken as is. `cwd` is used when it is a clone of the PR's repo.
    func buildMap(for pr: PullRequestRef, cwd: String?) async -> Result<ChangeMap, ChangeMapFailure>
    /// Cached per PR. Waits at most `waitingAtMost`; nil then, while the fetch continues for a later call.
    func pullRequestSize(_ pr: PullRequestRef, waitingAtMost: Duration) async -> PullRequestSize?
    /// For the turn context. `.unreadable` with the host's reason on failure.
    func pullRequestContent(_ pr: PullRequestRef) async -> PastedContent
    /// Stage A: cards from the host's file list and diff; no git, no edges.
    func quickMap(for pr: PullRequestRef) async -> Result<ChangeMap, ChangeMapFailure>
    /// True when the PR's code is on disk, so the git and graph step may run.
    func hasLocalCode(for pr: PullRequestRef, cwd: String?) async -> Bool
}

extension ChangeMapBuilding {
    public func pullRequestSize(_ pr: PullRequestRef, waitingAtMost: Duration) async -> PullRequestSize? { nil }
    public func quickMap(for pr: PullRequestRef) async -> Result<ChangeMap, ChangeMapFailure> {
        .failure(ChangeMapFailure("this build has no quick map"))
    }
    public func hasLocalCode(for pr: PullRequestRef, cwd: String?) async -> Bool { false }
    public func pullRequestContent(_ pr: PullRequestRef) async -> PastedContent {
        .unreadable("this build does not read pull requests")
    }
}

/// In words Canvas can say.
public struct ChangeMapFailure: Error, Sendable, Equatable {
    public var reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// What the paste learned about a board's PR, for the code-change author: diff, stage A cards, map island, plan.
/// Whoever has the facts fills the plan. One entry per board; a new PR replaces it.
public final class PullRequestMaterialStore: Sendable {
    public static let shared = PullRequestMaterialStore()

    /// How long to wait for a filling plan before writing without one.
    public static let planWaitSeconds: TimeInterval = 2

    public enum PlanState: Sendable, Equatable {
        case none
        case filling(since: Date)
        /// `plan` is nil when the call failed.
        case done
    }

    public enum MapStage: Sendable, Equatable, Codable {
        case none
        /// Cards from the host's file list and diff, no links yet.
        case quick
        /// With the calls between cards.
        case full
    }

    public struct Entry: Sendable, Equatable {
        public var pr: PullRequestRef
        public var diff: String
        public var mapIsland: String?
        public var mapStage: MapStage = .none
        /// The paste opening has not been given yet.
        public var openingPending = false
        public var cards: [ChangeMapCard] = []
        /// The diff cut to the top-ranked hunks (`DiffPick`).
        public var pickedDiff: String?
        public var planState: PlanState = .none
        public var plan: PresentationPlan?
        /// Overview timings: host read (`gh api`), plan call, overview written ahead.
        public var fetchedMs: Int?
        public var planMs: Int?
        public var islandMs: Int?
        /// Second pass (`#changes`, `#blast-radius`) timing, and the pasted card the PR came from.
        public var pass2Ms: Int?
        public var shownMs: Int?
        public var cardIsland: String?
    }

    private let entries = Mutex<[UUID: Entry]>([:])

    public init() {}

    /// Returns whether there was one.
    @discardableResult
    public func remove(board: UUID) -> Bool {
        entries.withLock { $0.removeValue(forKey: board) != nil }
    }

    private func edit(_ pr: PullRequestRef, _ board: UUID, _ change: (inout Entry) -> Void) {
        entries.withLock { all in
            var entry = all[board].flatMap { $0.pr == pr ? $0 : nil } ?? Entry(pr: pr, diff: "", mapIsland: nil)
            change(&entry)
            all[board] = entry
        }
    }

    public func setDiff(_ diff: String, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { $0.diff = diff }
    }

    public func setMap(diff: String, cards: [ChangeMapCard], pr: PullRequestRef, board: UUID) {
        edit(pr, board) {
            $0.diff = diff
            $0.cards = cards
        }
    }

    /// A later stage is never set back.
    public func setMapStage(_ stage: MapStage, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { if $0.mapStage != .full { $0.mapStage = stage } }
    }

    public func setOpeningPending(_ pending: Bool, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { $0.openingPending = pending }
    }

    public func setMapIsland(_ island: String, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { $0.mapIsland = island }
    }

    public func setPickedDiff(_ diff: String, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { $0.pickedDiff = diff }
    }

    /// False when one already runs or ended for this PR on this board.
    @discardableResult
    public func startPlan(pr: PullRequestRef, board: UUID, now: Date = Date()) -> Bool {
        var started = false
        edit(pr, board) { entry in
            guard entry.planState == .none else { return }
            entry.planState = .filling(since: now)
            started = true
        }
        return started
    }

    /// A supplied PR's head moved: drop the older head's plan, diff and cards so the paste plan runs again.
    public func restartPlan(pr: PullRequestRef, board: UUID) {
        edit(pr, board) {
            $0.planState = .none
            $0.plan = nil
            $0.pickedDiff = nil
            $0.cards = []
        }
    }

    public func finishPlan(_ plan: PresentationPlan?, pr: PullRequestRef, board: UUID) {
        edit(pr, board) {
            $0.planState = .done
            $0.plan = plan
        }
    }

    /// Milliseconds.
    public func noteOverview(pr: PullRequestRef, board: UUID, fetchedMs: Int? = nil, planMs: Int? = nil,
                             islandMs: Int? = nil, pass2Ms: Int? = nil, shownMs: Int? = nil) {
        edit(pr, board) {
            if let fetchedMs { $0.fetchedMs = fetchedMs }
            if let planMs { $0.planMs = planMs }
            if let islandMs { $0.islandMs = islandMs }
            if let pass2Ms { $0.pass2Ms = pass2Ms }
            if let shownMs { $0.shownMs = shownMs }
        }
    }

    /// Once the second pass ended.
    public func passesTraceLine(board: UUID, pass2Kept: Bool) -> String {
        let entry = entry(board: board)
        func value(_ ms: Int?) -> String { ms.map(String.init) ?? "-" }
        return "paste overview: pass1_ms=\(value(entry?.islandMs)) pass2_ms=\(value(entry?.pass2Ms))"
            + " shown_after_yes_ms=\(value(entry?.shownMs)) pass2_landed=\(pass2Kept)"
            + " pr=\(entry?.pr.shortName ?? "none")"
    }

    public func setCardIsland(_ island: String, pr: PullRequestRef, board: UUID) {
        edit(pr, board) { $0.cardIsland = island }
    }

    /// `-` for a step that did not finish.
    public func overviewTraceLine(board: UUID, shownAfterYesMs: Int, prepared: Bool) -> String {
        let entry = entry(board: board)
        func value(_ ms: Int?) -> String { ms.map(String.init) ?? "-" }
        return "paste overview: fetched_ms=\(value(entry?.fetchedMs)) plan_ms=\(value(entry?.planMs))"
            + " island_ms=\(value(entry?.islandMs)) pass1_ms=\(value(entry?.islandMs))"
            + " pass2_ms=\(value(entry?.pass2Ms)) shown_after_yes_ms=\(shownAfterYesMs)"
            + " prepared=\(prepared) pr=\(entry?.pr.shortName ?? "none")"
    }

    public func entry(board: UUID) -> Entry? {
        entries.withLock { $0[board] }
    }

    public func planFilling(board: UUID) -> Bool {
        if case .filling = entry(board: board)?.planState { return true }
        return false
    }

    /// Any board, also before the call started. Nil when no plan or the wait ran out.
    public func waitForPlan(pr: PullRequestRef, atMost seconds: TimeInterval) async -> PresentationPlan? {
        let deadline = Date().addingTimeInterval(seconds)
        func current() -> Entry? { entries.withLock { $0.values.first { $0.pr == pr } } }
        while current()?.planState != .done, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
        return current()?.plan
    }

    /// Nil when there is none or the wait ran out.
    public func waitForPlan(board: UUID, atMost seconds: TimeInterval) async -> PresentationPlan? {
        let deadline = Date().addingTimeInterval(seconds)
        while planFilling(board: board), Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(200))
        }
        return entry(board: board)?.plan
    }
}
