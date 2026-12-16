import Foundation
import Base
import RuntimeCore

/// The web's change-map port. The browser cannot call GitHub's REST API or run git, so every answer
/// comes from the pull request the host read itself. In AssemblyCore because it needs
/// `EngineSuppliedPullRequests`.
public final class WebChangeMapBuilder: ChangeMapBuilding {
    private let supplied: EngineSuppliedPullRequests

    public init(supplied: EngineSuppliedPullRequests) {
        self.supplied = supplied
    }

    /// The Mac's words when the host gave nothing (`ChangeMapBuilder.quickMap`).
    static let noFileList = "The host gave no file list for that PR."

    // MARK: - The map

    /// No git and no graph on the web: the full map is the quick one.
    public func buildMap(for pr: PullRequestRef, cwd: String?) async -> Result<ChangeMap, ChangeMapFailure> {
        await quickMap(for: pr)
    }

    /// `ChangeMapBuilder.quickMap` with the supplied diff in place of
    /// `PullRequestHosts.quickDiff`.
    public func quickMap(for pr: PullRequestRef) async -> Result<ChangeMap, ChangeMapFailure> {
        let started = ContinuousClock.now
        guard let found = supplied.pullRequest(for: pr), !found.diff.isEmpty else {
            return .failure(ChangeMapFailure(Self.noFileList))
        }
        let files = ChangeMapLayout.parseDiff(found.diff)
        guard !files.isEmpty else { return .failure(ChangeMapFailure("That PR has no changes I can map.")) }
        let title = found.title.isEmpty ? pr.shortName : found.title
        let layout = ChangeMapLayout.layout(prName: pr.shortName, title: title, files: files,
                                            graph: CallGraph(), worktree: "")
        Trace.line("change-map: quick map \(pr.shortName) \(layout.cards.count) cards in \(Self.seconds(since: started))"
                   + " (supplied\(found.truncated ? ", diff cut" : ""))")
        return .success(ChangeMap(title: "\(pr.shortName) · \(title)", document: layout.document,
                                  cards: layout.cards, worktree: "", partial: true, diff: found.diff))
    }

    /// The code is never on disk here.
    public func hasLocalCode(for pr: PullRequestRef, cwd: String?) async -> Bool { false }

    // MARK: - Size

    /// The supplied counts, which cover the whole PR even when its diff was cut. Nil when the host
    /// did not supply the PR. Never waits.
    public func pullRequestSize(_ pr: PullRequestRef, waitingAtMost limit: Duration) async -> PullRequestSize? {
        guard let found = supplied.pullRequest(for: pr) else { return nil }
        let files = found.files > 0 ? found.files : Self.diffFiles(found.diff).count + found.omitted.count
        return PullRequestSize(files: files, additions: found.additions, deletions: found.deletions)
    }

    // MARK: - Content

    /// The supplied PR as `PullRequestHosts.content` writes a GitHub PR.
    public func pullRequestContent(_ pr: PullRequestRef) async -> PastedContent {
        let started = ContinuousClock.now
        let content: PastedContent
        if let found = supplied.pullRequest(for: pr) {
            content = .read(title: found.title, text: Self.text(found).text(for: pr), via: "GitHub, signed in")
        } else {
            content = .unreadable("the host gave nothing for that PR")
        }
        Trace.line("paste content: pull request \(pr.shortName) \(content.traceName) "
                   + "chars=\(content.characters) in \(Self.seconds(since: started)) (supplied)"
                   + (content.unreadableReason.map { " reason=\($0)" } ?? ""))
        return content
    }

    /// The supplied facts in the shape GitHub's REST API gives the Mac.
    static func text(_ pr: SuppliedPullRequest) -> PullRequestText {
        func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }
        let state: String = switch pr.state {
        case "merged": "closed"
        case "draft": "open"
        default: pr.state
        }
        // The diff's files in order, then the ones cut from it, as many as
        // the Mac lists.
        var files = diffFiles(pr.diff)
        let listed = Set(files.map(\.path))
        let cut = pr.omitted.filter { !listed.contains($0.path) }
            .map { PullRequestText.File(path: $0.path, additions: $0.additions, deletions: $0.deletions) }
        files += cut
        files = Array(files.prefix(PullRequestText.fileLimit))
        let cutListed = files.filter { file in cut.contains { $0.path == file.path } }.count
        return PullRequestText(
            hostName: "GitHub",
            title: pr.title,
            state: nonEmpty(state),
            merged: pr.state == "merged",
            draft: pr.state == "draft",
            author: nonEmpty(pr.author),
            base: nonEmpty(pr.baseRef),
            head: nonEmpty(pr.headRef),
            description: nonEmpty(pr.body),
            files: files,
            totalFiles: pr.files > 0 ? max(pr.files, files.count) : nil,
            commits: pr.commits.prefix(PullRequestText.commentLimit)
                .map { PullRequestText.Commit(sha: nonEmpty($0.sha), message: $0.subject) },
            reviewComments: pr.reviewComments.prefix(PullRequestText.commentLimit)
                .map { PullRequestText.Comment(author: nonEmpty($0.author), path: $0.path, body: $0.text) },
            issueComments: pr.issueComments.prefix(PullRequestText.commentLimit)
                .map { PullRequestText.Comment(author: nonEmpty($0.author), body: $0.text) },
            cutFiles: cutListed)
    }

    /// Each file of a unified diff with GitHub's status word and line counts. Unlike
    /// `ChangeMapLayout.parseDiff` it keeps files with no hunks.
    static func diffFiles(_ diff: String) -> [PullRequestText.File] {
        var files: [PullRequestText.File] = []
        var file: PullRequestText.File?
        var inHunk = false
        func close() {
            if let file { files.append(file) }
            file = nil
            inHunk = false
        }
        for raw in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if raw.hasPrefix("diff --git ") {
                close()
                // "diff --git a/x b/y": the new path, until a later header says it plainly.
                let header = raw.dropFirst("diff --git ".count)
                let path = header.range(of: " b/", options: .backwards).map { String(header[$0.upperBound...]) }
                    ?? String(header)
                file = PullRequestText.File(path: path, status: "modified", additions: 0, deletions: 0)
                continue
            }
            guard file != nil else { continue }
            if inHunk {
                if raw.hasPrefix("+") { file?.additions? += 1 } else if raw.hasPrefix("-") { file?.deletions? += 1 }
                continue
            }
            if raw.hasPrefix("@@") { inHunk = true }
            else if raw.hasPrefix("new file mode") { file?.status = "added" }
            else if raw.hasPrefix("deleted file mode") { file?.status = "removed" }
            else if raw.hasPrefix("rename to ") { file?.status = "renamed"; file?.path = String(raw.dropFirst("rename to ".count)) }
            else if raw.hasPrefix("copy to ") { file?.status = "copied"; file?.path = String(raw.dropFirst("copy to ".count)) }
            else if raw.hasPrefix("+++ b/") { file?.path = String(raw.dropFirst("+++ b/".count)) }
            else if raw.hasPrefix("--- a/"), file?.status == "removed" { file?.path = String(raw.dropFirst("--- a/".count)) }
        }
        close()
        return files
    }

    /// "1.2s", for trace lines.
    static func seconds(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        let value = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return String(format: "%.1fs", value)
    }
}
