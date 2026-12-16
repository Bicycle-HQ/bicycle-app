import Foundation

/// A GitHub PR, issue or repository link shown as a card. Any other github.com link is `nil` and stays a Preview island.
public struct GitHubRef: Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, Equatable {
        case pullRequest
        case issue
        case repository
    }

    public let owner: String
    public let repo: String
    public let kind: Kind
    /// The PR or issue number; `nil` for a repository.
    public let number: Int?

    public init(owner: String, repo: String, kind: Kind, number: Int?) {
        self.owner = owner
        self.repo = repo
        self.kind = kind
        self.number = number
    }

    /// First path segments GitHub reserves; never an owner.
    private static let reservedOwners: Set<String> = [
        "settings", "orgs", "marketplace", "notifications", "explore", "topics",
        "sponsors", "login", "new", "organizations", "features", "pulls", "issues",
    ]

    /// Ignores query, fragment, and anything after the number (`/files`, `/commits`).
    public static func parse(_ text: String) -> GitHubRef? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), host == "github.com" || host == "www.github.com"
        else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard parts.count >= 2, !reservedOwners.contains(parts[0].lowercased()) else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo.removeLast(4) }
        guard !repo.isEmpty else { return nil }
        if parts.count == 2 {
            return GitHubRef(owner: owner, repo: repo, kind: .repository, number: nil)
        }
        guard parts.count >= 4, let number = Int(parts[3]), number > 0 else { return nil }
        switch parts[2] {
        case "pull": return GitHubRef(owner: owner, repo: repo, kind: .pullRequest, number: number)
        case "issues": return GitHubRef(owner: owner, repo: repo, kind: .issue, number: number)
        default: return nil
        }
    }

    /// The cleaned link "Open on GitHub" opens.
    public var url: URL {
        switch kind {
        case .pullRequest: return URL(string: "https://github.com/\(owner)/\(repo)/pull/\(number ?? 0)")!
        case .issue: return URL(string: "https://github.com/\(owner)/\(repo)/issues/\(number ?? 0)")!
        case .repository: return URL(string: "https://github.com/\(owner)/\(repo)")!
        }
    }

    /// Before load: `owner/repo#28`.
    public var shortName: String {
        number.map { "\(owner)/\(repo)#\($0)" } ?? "\(owner)/\(repo)"
    }

    /// Without the binary.
    public var cliArguments: [String] {
        switch kind {
        case .pullRequest:
            return ["pr", "view", url.absoluteString, "--json",
                    "number,title,state,isDraft,url,author,body,additions,deletions,changedFiles,"
                    + "reviewDecision,statusCheckRollup"]
        case .issue:
            return ["issue", "view", url.absoluteString, "--json",
                    "number,title,state,url,author,body,labels"]
        case .repository:
            return ["repo", "view", "\(owner)/\(repo)", "--json",
                    "nameWithOwner,description,stargazerCount,url"]
        }
    }
}

/// Kept on the island so the card survives relaunch without asking again.
public struct GitHubSnapshot: Codable, Sendable, Equatable {
    public enum State: String, Codable, Sendable, Equatable {
        case open, draft, merged, closed
    }

    /// Skipped and neutral runs count as passed.
    public struct Checks: Codable, Sendable, Equatable {
        public var passed: Int
        public var failed: Int
        public var pending: Int
        /// So a verdict can name them; `nil` on older cards.
        public var failedNames: [String]?

        public init(passed: Int, failed: Int, pending: Int, failedNames: [String]? = nil) {
            self.passed = passed
            self.failed = failed
            self.pending = pending
            self.failedNames = failedNames
        }
    }

    public var kind: GitHubRef.Kind
    public var number: Int?
    public var title: String
    public var url: URL
    public var state: State?
    public var author: String?
    /// A repository's is its one-line description.
    public var body: String
    public var additions: Int?
    public var deletions: Int?
    public var changedFiles: Int?
    /// GitHub's word: `APPROVED`, `CHANGES_REQUESTED`, `REVIEW_REQUIRED`.
    public var reviewDecision: String?
    public var checks: Checks?
    public var labels: [String]
    public var stars: Int?
    public var fetchedAt: Date

    public enum DecodeError: Error { case unexpectedShape }

    public static func decode(_ data: Data, ref: GitHubRef, fetchedAt: Date) throws -> GitHubSnapshot {
        guard let row = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw DecodeError.unexpectedShape }
        let url = (row["url"] as? String).flatMap(URL.init(string:)) ?? ref.url

        if ref.kind == .repository {
            guard let name = row["nameWithOwner"] as? String else { throw DecodeError.unexpectedShape }
            return GitHubSnapshot(
                kind: .repository, number: nil, title: name, url: url, state: nil, author: nil,
                body: row["description"] as? String ?? "", additions: nil, deletions: nil,
                changedFiles: nil, reviewDecision: nil, checks: nil, labels: [],
                stars: row["stargazerCount"] as? Int, fetchedAt: fetchedAt
            )
        }

        guard let title = row["title"] as? String, let rawState = row["state"] as? String
        else { throw DecodeError.unexpectedShape }
        var state: State
        switch rawState.uppercased() {
        case "MERGED": state = .merged
        case "CLOSED": state = .closed
        default: state = .open
        }
        if state == .open, row["isDraft"] as? Bool == true { state = .draft }
        let review = (row["reviewDecision"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let labels = (row["labels"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []

        return GitHubSnapshot(
            kind: ref.kind, number: row["number"] as? Int ?? ref.number, title: title, url: url,
            state: state, author: (row["author"] as? [String: Any])?["login"] as? String,
            body: row["body"] as? String ?? "",
            additions: row["additions"] as? Int, deletions: row["deletions"] as? Int,
            changedFiles: row["changedFiles"] as? Int, reviewDecision: review,
            checks: (row["statusCheckRollup"] as? [[String: Any]]).map(Self.count(checks:)),
            labels: labels, stars: nil, fetchedAt: fetchedAt
        )
    }

    /// A `CheckRun` has status and conclusion; a `StatusContext` has one state.
    private static func count(checks: [[String: Any]]) -> Checks {
        var result = Checks(passed: 0, failed: 0, pending: 0)
        for check in checks {
            let verdict: String
            if let state = check["state"] as? String {
                verdict = state.uppercased()
            } else if (check["status"] as? String)?.uppercased() == "COMPLETED" {
                verdict = (check["conclusion"] as? String ?? "").uppercased()
            } else {
                verdict = "PENDING"
            }
            switch verdict {
            case "SUCCESS", "NEUTRAL", "SKIPPED": result.passed += 1
            case "PENDING", "EXPECTED", "QUEUED", "IN_PROGRESS", "": result.pending += 1
            default:
                result.failed += 1
                if let name = (check["name"] as? String) ?? (check["context"] as? String), !name.isEmpty {
                    result.failedNames = (result.failedNames ?? []) + [name]
                }
            }
        }
        return result
    }

    /// `#28 Warm start`, or the repository's name.
    public var heading: String {
        number.map { "#\($0) \(title)" } ?? title
    }
}

/// `snapshot` is `nil` while the GitHub CLI is still answering.
public struct GitHubCard: Codable, Sendable, Equatable {
    public var url: URL
    public var snapshot: GitHubSnapshot?

    public init(url: URL, snapshot: GitHubSnapshot? = nil) {
        self.url = url
        self.snapshot = snapshot
    }
}
