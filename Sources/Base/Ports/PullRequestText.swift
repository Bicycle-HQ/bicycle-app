import Foundation

/// A pasted pull request as text for the turn context: title, state, author, branches, description, files,
/// commits and both kinds of comment. One formatter for every host, so the models read the same layout.
public struct PullRequestText: Sendable, Equatable {
    /// One changed file, as `- path (+a, -d, status)`.
    public struct File: Sendable, Equatable {
        public var path: String
        public var status: String?
        public var additions: Int?
        public var deletions: Int?

        public init(path: String, status: String? = nil, additions: Int? = nil, deletions: Int? = nil) {
            self.path = path
            self.status = status
            self.additions = additions
            self.deletions = deletions
        }
    }

    public struct Commit: Sendable, Equatable {
        public var sha: String?
        /// The whole message; its first non-empty line is listed.
        public var message: String

        public init(sha: String?, message: String) {
            self.sha = sha
            self.message = message
        }
    }

    /// A review comment (`path` and `line` say where) or a conversation comment.
    public struct Comment: Sendable, Equatable {
        public var author: String?
        public var path: String?
        public var line: Int?
        public var body: String

        public init(author: String?, path: String? = nil, line: Int? = nil, body: String) {
            self.author = author
            self.path = path
            self.line = line
            self.body = body
        }
    }

    /// How many changed files the text lists.
    public static let fileLimit = 100
    /// How many commits and comments of each kind a host reads.
    public static let commentLimit = 50
    /// The longest comment body the text keeps.
    public static let commentChars = 600

    /// "GitHub", "GitLab", "Bitbucket".
    public var hostName: String
    public var title: String
    /// The host's state word, any case ("open", "closed", "merged", "opened").
    public var state: String?
    /// The host says it was merged (its state may say "closed").
    public var merged: Bool
    public var draft: Bool
    public var author: String?
    public var base: String?
    public var head: String?
    public var description: String?
    /// The files listed, in the host's order, at most `fileLimit` of them.
    public var files: [File]
    /// How many files the PR changes; the list's length when nil.
    public var totalFiles: Int?
    public var commits: [Commit]
    public var reviewComments: [Comment]
    public var issueComments: [Comment]
    /// Listed files with no changes in the host's diff because it was cut for size. 0 for a host that read the API.
    public var cutFiles: Int

    public init(hostName: String, title: String, state: String? = nil, merged: Bool = false, draft: Bool = false,
                author: String? = nil, base: String? = nil, head: String? = nil, description: String? = nil,
                files: [File] = [], totalFiles: Int? = nil, commits: [Commit] = [],
                reviewComments: [Comment] = [], issueComments: [Comment] = [], cutFiles: Int = 0) {
        self.hostName = hostName
        self.title = title
        self.state = state
        self.merged = merged
        self.draft = draft
        self.author = author
        self.base = base
        self.head = head
        self.description = description
        self.files = files
        self.totalFiles = totalFiles
        self.commits = commits
        self.reviewComments = reviewComments
        self.issueComments = issueComments
        self.cutFiles = cutFiles
    }

    /// The text, headed "Pull request owner/repo#n on GitHub: title".
    public func text(for pr: PullRequestRef) -> String {
        var lines = ["Pull request \(pr.shortName) on \(hostName): \(title)"]
        var facts: [String] = []
        let state = state?.lowercased()
        if let state { facts.append("state \(state)") }
        if state != "merged", merged { facts.append("merged") }
        if draft { facts.append("draft") }
        if let author { facts.append("by \(author)") }
        if let base, let head { facts.append("merges \(head) into \(base)") }
        if !facts.isEmpty { lines.append(facts.joined(separator: ", ")) }
        lines.append("Description:\n" + (description ?? "(none)"))
        if !files.isEmpty {
            let total = totalFiles ?? files.count
            let more = total > files.count ? ", the first \(files.count) listed" : ""
            lines.append("Changed files (\(total)\(more)):\n" + files.map(Self.fileLine).joined(separator: "\n"))
            if cutFiles > 0 {
                lines.append("The diff was cut for size: \(cutFiles) of these file\(cutFiles == 1 ? "" : "s") "
                             + "have no changes in it.")
            }
        }
        lines += [commitText, Self.commentText(reviewComments, review: true),
                  Self.commentText(issueComments, review: false)].filter { !$0.isEmpty }
        return lines.joined(separator: "\n")
    }

    /// `- path (+a, -d, status)`; the parenthesis only when there is something in it.
    static func fileLine(_ file: File) -> String {
        var counts: [String] = []
        if let added = file.additions { counts.append("+\(added)") }
        if let removed = file.deletions { counts.append("-\(removed)") }
        if let status = file.status { counts.append(status) }
        return "- \(file.path)" + (counts.isEmpty ? "" : " (\(counts.joined(separator: ", ")))")
    }

    /// "Commits (n):" and each commit's first message line. Empty when there are none.
    var commitText: String {
        let lines = commits.compactMap { commit -> String? in
            guard let first = commit.message.split(whereSeparator: \.isNewline).first else { return nil }
            let sha = commit.sha.map { String($0.prefix(7)) + " " } ?? ""
            return "- " + sha + first.trimmingCharacters(in: .whitespaces)
        }
        return lines.isEmpty ? "" : "Commits (\(lines.count)):\n" + lines.joined(separator: "\n")
    }

    /// The review comments (with file and line) or the conversation comments, each with its author. Empty when none.
    static func commentText(_ comments: [Comment], review: Bool) -> String {
        let entries = comments.compactMap { comment -> String? in
            var body = comment.body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { return nil }
            if body.count > commentChars { body = String(body.prefix(commentChars)) + "…" }
            let author = comment.author ?? "someone"
            var place = ""
            if review, let path = comment.path {
                place = " on " + path + (comment.line.map { ":\($0)" } ?? "")
            }
            return "- \(author)\(place): " + body.replacingOccurrences(of: "\n", with: " ")
        }
        guard !entries.isEmpty else { return "" }
        let heading = review ? "Review comments" : "Conversation comments"
        return "\(heading) (\(entries.count)):\n" + entries.joined(separator: "\n")
    }
}
