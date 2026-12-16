import Foundation

/// A GitHub pull request the host read itself and handed to the core (`CoreEvent.pullRequest`).
/// The host caps the lists (50 each) and cuts `diff` at whole files (listed in `omitted`); counts cover the whole PR.
/// Wire shape: `core-protocol`'s `SuppliedPullRequest`.
public struct SuppliedPullRequest: Codable, Sendable, Equatable {
    public struct Commit: Codable, Sendable, Equatable {
        public var sha: String
        public var author: String
        /// The first line of the commit message.
        public var subject: String

        public init(sha: String, author: String, subject: String) {
            self.sha = sha
            self.author = author
            self.subject = subject
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: WireKey.self)
            sha = try c.or("sha", "")
            author = try c.or("author", "")
            subject = try c.or("subject", "")
        }
    }

    /// A comment on a line of a file (`path` set) or on the conversation.
    public struct Comment: Codable, Sendable, Equatable {
        public var author: String
        public var path: String?
        public var text: String

        public init(author: String, path: String? = nil, text: String) {
            self.author = author
            self.path = path
            self.text = text
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: WireKey.self)
            author = try c.or("author", "")
            path = try c.opt("path")
            text = try c.or("text", "")
        }
    }

    /// A file whose changes were cut from `diff` for size.
    public struct OmittedFile: Codable, Sendable, Equatable {
        public var path: String
        public var additions: Int
        public var deletions: Int

        public init(path: String, additions: Int, deletions: Int) {
            self.path = path
            self.additions = additions
            self.deletions = deletions
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: WireKey.self)
            path = try c.req("path")
            additions = try c.or("additions", 0)
            deletions = try c.or("deletions", 0)
        }
    }

    /// Always "github" for now.
    public var host: String
    public var owner: String
    public var repo: String
    public var number: Int
    public var url: String
    public var title: String
    public var author: String
    /// "open", "closed", "merged" or "draft", as the page shows it.
    public var state: String
    public var baseRef: String
    public var headRef: String
    /// The description, as written.
    public var body: String
    public var headSHA: String?
    /// A hash of `diff`: tells a new head from the same one when the page gave no head SHA.
    public var diffHash: String
    public var commits: [Commit]
    public var reviewComments: [Comment]
    /// Conversation comments; their `path` is nil.
    public var issueComments: [Comment]
    public var diff: String
    public var truncated: Bool
    public var omitted: [OmittedFile]
    public var files: Int
    public var additions: Int
    public var deletions: Int

    public init(host: String = "github", owner: String, repo: String, number: Int, url: String,
                title: String = "", author: String = "", state: String = "open",
                baseRef: String = "", headRef: String = "", body: String = "",
                headSHA: String? = nil, diffHash: String = "", commits: [Commit] = [],
                reviewComments: [Comment] = [], issueComments: [Comment] = [],
                diff: String = "", truncated: Bool = false, omitted: [OmittedFile] = [],
                files: Int = 0, additions: Int = 0, deletions: Int = 0) {
        self.host = host
        self.owner = owner
        self.repo = repo
        self.number = number
        self.url = url
        self.title = title
        self.author = author
        self.state = state
        self.baseRef = baseRef
        self.headRef = headRef
        self.body = body
        self.headSHA = headSHA
        self.diffHash = diffHash
        self.commits = commits
        self.reviewComments = reviewComments
        self.issueComments = issueComments
        self.diff = diff
        self.truncated = truncated
        self.omitted = omitted
        self.files = files
        self.additions = additions
        self.deletions = deletions
    }

    /// The repo, number and link are required; every other field falls back to empty, as the TS codec reads it.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: WireKey.self)
        host = try c.req("host")
        owner = try c.req("owner")
        repo = try c.req("repo")
        number = try c.req("number")
        url = try c.req("url")
        title = try c.or("title", "")
        author = try c.or("author", "")
        state = try c.or("state", "open")
        baseRef = try c.or("baseRef", "")
        headRef = try c.or("headRef", "")
        body = try c.or("body", "")
        headSHA = try c.opt("headSHA")
        diffHash = try c.or("diffHash", "")
        commits = try c.or("commits", [])
        reviewComments = try c.or("reviewComments", [])
        issueComments = try c.or("issueComments", [])
        diff = try c.or("diff", "")
        truncated = try c.or("truncated", false)
        omitted = try c.or("omitted", [])
        files = try c.or("files", 0)
        additions = try c.or("additions", 0)
        deletions = try c.or("deletions", 0)
    }

    /// The key it is kept under: its ref's `suppliedKey`.
    public var key: String { PullRequestRef(supplied: self).suppliedKey }
}

extension PullRequestRef {
    /// The PR a host supplied, as a link to it would name it.
    public init(supplied pr: SuppliedPullRequest) {
        self.init(host: .github, domain: "github.com", owner: pr.owner, repo: pr.repo, number: pr.number, url: pr.url)
    }

    /// "github.com/owner/repo#n", lower-cased: the key a supplied PR is kept under.
    public var suppliedKey: String { "\(domain)/\(owner)/\(repo)#\(number)".lowercased() }
}
