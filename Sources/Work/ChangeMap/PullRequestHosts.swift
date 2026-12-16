import Base
import Runtime
import Foundation

struct FetchSpec: Sendable, Equatable {
    var url: String
    var ref: String
}

struct ResolvedPullRequest: Sendable {
    var title: String
    var cloneURL: String
    /// Where the PR's head commit lives (a fork's branch, on Bitbucket).
    var head: FetchSpec
    var headSHA: String?
    /// A commit on the base side, when the host names one (Bitbucket's is short).
    var baseSHA: String?
    var base: FetchSpec
}

enum PullRequestHosts {
    static let timeout: TimeInterval = 20

    static func hostName(_ host: PullRequestRef.Host) -> String {
        switch host {
        case .github: "GitHub"
        case .gitlab: "GitLab"
        case .bitbucket: "Bitbucket"
        case .local: "the local folder"
        }
    }

    static let localFolderUnknown = "I don't know which folder that change is in, so I can't map it."

    /// A local change never gets here: `ChangeMapBuilder` maps it from its folder.
    static func resolve(_ pr: PullRequestRef) async -> Result<ResolvedPullRequest, ChangeMapFailure> {
        switch pr.host {
        case .github: await github(pr)
        case .gitlab: await gitlab(pr)
        case .bitbucket: await bitbucket(pr)
        case .local: .failure(ChangeMapFailure(localFolderUnknown))
        }
    }

    /// GitLab gives the file count only; Bitbucket's first diffstat page covers up to 500 files. Nil when the host could not be asked.
    static func size(_ pr: PullRequestRef) async -> PullRequestSize? {
        func int(_ value: Any?) -> Int? {
            if let number = value as? NSNumber { return number.intValue }
            if let text = value as? String { return Int(text.trimmingCharacters(in: CharacterSet(charactersIn: "+"))) }
            return nil
        }
        switch pr.host {
        case .local:
            return await OffPool.run { pr.localPath.flatMap(ChangeMapRepository.localSize) }
        case .github:
            let api = "https://api.github.com/repos/\(pr.owner)/\(pr.repo)/pulls/\(pr.number)"
            var headers = ["Accept": "application/vnd.github+json"]
            if let token = await OffPool.run({ githubToken() }) { headers["Authorization"] = "Bearer \(token)" }
            guard case let .success(json) = await getJSON(api, headers: headers, host: .github),
                  let files = int(json["changed_files"]) else { return nil }
            return PullRequestSize(files: files, additions: int(json["additions"]), deletions: int(json["deletions"]))
        case .gitlab:
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let project = "\(pr.owner)/\(pr.repo)".addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let api = "https://\(pr.domain)/api/v4/projects/\(project)/merge_requests/\(pr.number)"
            guard case let .success(json) = await getJSON(api, headers: [:], host: .gitlab),
                  let files = int(json["changes_count"]) else { return nil }
            return PullRequestSize(files: files, additions: nil, deletions: nil)
        case .bitbucket:
            let api = "https://api.bitbucket.org/2.0/repositories/\(pr.owner)/\(pr.repo)/pullrequests/"
                + "\(pr.number)/diffstat?pagelen=500"
            guard case let .success(json) = await getJSON(api, headers: [:], host: .bitbucket),
                  let values = json["values"] as? [[String: Any]] else { return nil }
            return PullRequestSize(files: values.count,
                                   additions: values.reduce(0) { $0 + (int($1["lines_added"]) ?? 0) },
                                   deletions: values.reduce(0) { $0 + (int($1["lines_removed"]) ?? 0) })
        }
    }

    // MARK: - Hosts

    private static func github(_ pr: PullRequestRef) async -> Result<ResolvedPullRequest, ChangeMapFailure> {
        let api = "https://api.github.com/repos/\(pr.owner)/\(pr.repo)/pulls/\(pr.number)"
        var headers = ["Accept": "application/vnd.github+json"]
        if let token = await OffPool.run({ githubToken() }) { headers["Authorization"] = "Bearer \(token)" }
        switch await getJSON(api, headers: headers, host: .github) {
        case let .failure(failure): return .failure(failure)
        case let .success(json):
            let base = json["base"] as? [String: Any]
            let head = json["head"] as? [String: Any]
            let clone = (base?["repo"] as? [String: Any])?["clone_url"] as? String
                ?? "https://\(pr.domain)/\(pr.owner)/\(pr.repo).git"
            return .success(ResolvedPullRequest(
                title: json["title"] as? String ?? "",
                cloneURL: clone,
                head: FetchSpec(url: clone, ref: "refs/pull/\(pr.number)/head"),
                headSHA: head?["sha"] as? String,
                baseSHA: base?["sha"] as? String,
                base: FetchSpec(url: clone, ref: "refs/heads/\(base?["ref"] as? String ?? "main")")))
        }
    }

    private static func gitlab(_ pr: PullRequestRef) async -> Result<ResolvedPullRequest, ChangeMapFailure> {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let project = "\(pr.owner)/\(pr.repo)".addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
        let api = "https://\(pr.domain)/api/v4/projects/\(project)/merge_requests/\(pr.number)"
        switch await getJSON(api, headers: [:], host: .gitlab) {
        case let .failure(failure): return .failure(failure)
        case let .success(json):
            let refs = json["diff_refs"] as? [String: Any]
            let clone = "https://\(pr.domain)/\(pr.owner)/\(pr.repo).git"
            return .success(ResolvedPullRequest(
                title: json["title"] as? String ?? "",
                cloneURL: clone,
                head: FetchSpec(url: clone, ref: "refs/merge-requests/\(pr.number)/head"),
                headSHA: refs?["head_sha"] as? String ?? json["sha"] as? String,
                baseSHA: refs?["base_sha"] as? String,
                base: FetchSpec(url: clone, ref: "refs/heads/\(json["target_branch"] as? String ?? "main")")))
        }
    }

    private static func bitbucket(_ pr: PullRequestRef) async -> Result<ResolvedPullRequest, ChangeMapFailure> {
        let api = "https://api.bitbucket.org/2.0/repositories/\(pr.owner)/\(pr.repo)/pullrequests/\(pr.number)"
        switch await getJSON(api, headers: [:], host: .bitbucket) {
        case let .failure(failure): return .failure(failure)
        case let .success(json):
            let source = json["source"] as? [String: Any]
            let destination = json["destination"] as? [String: Any]
            func repo(_ side: [String: Any]?) -> String? {
                ((side?["repository"] as? [String: Any])?["full_name"] as? String)
                    .map { "https://bitbucket.org/\($0).git" }
            }
            func branch(_ side: [String: Any]?) -> String? { (side?["branch"] as? [String: Any])?["name"] as? String }
            func commit(_ side: [String: Any]?) -> String? { (side?["commit"] as? [String: Any])?["hash"] as? String }
            let clone = repo(destination) ?? "https://bitbucket.org/\(pr.owner)/\(pr.repo).git"
            guard let sourceBranch = branch(source) else {
                return .failure(ChangeMapFailure("I couldn't fetch that PR. Bitbucket did not say which branch it is on."))
            }
            return .success(ResolvedPullRequest(
                title: json["title"] as? String ?? "",
                cloneURL: clone,
                head: FetchSpec(url: repo(source) ?? clone, ref: "refs/heads/\(sourceBranch)"),
                headSHA: nil,
                baseSHA: commit(destination),
                base: FetchSpec(url: clone, ref: "refs/heads/\(branch(destination) ?? "main")")))
        }
    }

    // MARK: - The diff from the API

    /// 100 files a page.
    static let quickDiffPages = 3

    /// GitHub only; other hosts return `nil` and wait for the git step. Files without a patch are left out.
    static func quickDiff(_ pr: PullRequestRef) async -> (title: String, diff: String)? {
        guard pr.host == .github else { return nil }
        let api = "https://api.github.com/repos/\(pr.owner)/\(pr.repo)/pulls/\(pr.number)"
        var headers = ["Accept": "application/vnd.github+json"]
        if let token = await OffPool.run({ githubToken() }) { headers["Authorization"] = "Bearer \(token)" }
        guard case let .success(json) = await getJSON(api, headers: headers, host: .github) else { return nil }
        var parts: [String] = []
        for page in 1...quickDiffPages {
            guard case let .success(value) = await getValue(api + "/files?per_page=100&page=\(page)",
                                                            headers: headers, host: .github),
                  let rows = value as? [[String: Any]] else { break }
            for row in rows {
                guard let path = row["filename"] as? String, let patch = row["patch"] as? String else { continue }
                let status = row["status"] as? String
                let old = (row["previous_filename"] as? String) ?? path
                let from = status == "added" ? "/dev/null" : "a/" + old
                let to = status == "removed" ? "/dev/null" : "b/" + path
                parts.append("diff --git a/\(old) b/\(path)\n--- \(from)\n+++ \(to)\n" + patch)
            }
            if rows.count < 100 { break }
        }
        guard !parts.isEmpty else { return nil }
        return (json["title"] as? String ?? "", parts.joined(separator: "\n"))
    }

    // MARK: - Content

    static let contentFileLimit = PullRequestText.fileLimit

    /// GitLab's merge request answer has no file list. `.unreadable` carries the host's reason; layout is `PullRequestText`'s.
    static func content(_ pr: PullRequestRef) async -> PastedContent {
        func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
        func string(_ value: Any?) -> String? {
            guard let text = value as? String, !text.isEmpty else { return nil }
            return text
        }
        func file(_ path: String, _ status: String?, _ added: Int?, _ removed: Int?) -> PullRequestText.File {
            PullRequestText.File(path: path, status: status, additions: added, deletions: removed)
        }
        let name = hostName(pr.host)
        let json: [String: Any]
        var files: [PullRequestText.File] = []
        var commits: [PullRequestText.Commit] = []
        var reviewComments: [PullRequestText.Comment] = []
        var issueComments: [PullRequestText.Comment] = []
        switch pr.host {
        case .local:
            // Only pasted links are read here, and a paste is never a local change.
            return .unreadable(localFolderUnknown)
        case .github:
            let api = "https://api.github.com/repos/\(pr.owner)/\(pr.repo)/pulls/\(pr.number)"
            var headers = ["Accept": "application/vnd.github+json"]
            if let token = await OffPool.run({ githubToken() }) { headers["Authorization"] = "Bearer \(token)" }
            switch await getJSON(api, headers: headers, host: .github) {
            case let .failure(failure): return .unreadable(contentReason(failure))
            case let .success(found): json = found
            }
            // The overview includes commits and both kinds of comment.
            let issue = "https://api.github.com/repos/\(pr.owner)/\(pr.repo)/issues/\(pr.number)"
            async let commitRows = githubCommits(api + "/commits?per_page=\(contentCommentLimit)", headers: headers)
            async let reviewRows = githubComments(api + "/comments?per_page=\(contentCommentLimit)",
                                                  headers: headers, review: true)
            async let issueRows = githubComments(issue + "/comments?per_page=\(contentCommentLimit)",
                                                 headers: headers, review: false)
            if case let .success(value) = await getValue(api + "/files?per_page=\(contentFileLimit)",
                                                         headers: headers, host: .github),
               let rows = value as? [[String: Any]] {
                files = rows.compactMap { row in
                    string(row["filename"]).map {
                        file($0, string(row["status"]), int(row["additions"]), int(row["deletions"]))
                    }
                }
            }
            commits = await commitRows
            reviewComments = await reviewRows
            issueComments = await issueRows
        case .gitlab:
            var allowed = CharacterSet.alphanumerics
            allowed.insert(charactersIn: "-._~")
            let project = "\(pr.owner)/\(pr.repo)".addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let api = "https://\(pr.domain)/api/v4/projects/\(project)/merge_requests/\(pr.number)"
            switch await getJSON(api, headers: [:], host: .gitlab) {
            case let .failure(failure): return .unreadable(contentReason(failure))
            case let .success(found): json = found
            }
        case .bitbucket:
            let api = "https://api.bitbucket.org/2.0/repositories/\(pr.owner)/\(pr.repo)/pullrequests/\(pr.number)"
            switch await getJSON(api, headers: [:], host: .bitbucket) {
            case let .failure(failure): return .unreadable(contentReason(failure))
            case let .success(found): json = found
            }
            if case let .success(stat) = await getJSON(api + "/diffstat?pagelen=\(contentFileLimit)",
                                                       headers: [:], host: .bitbucket),
               let rows = stat["values"] as? [[String: Any]] {
                files = rows.compactMap { row in
                    let side = (row["new"] as? [String: Any]) ?? (row["old"] as? [String: Any])
                    return string(side?["path"]).map {
                        file($0, string(row["status"]), int(row["lines_added"]), int(row["lines_removed"]))
                    }
                }
            }
        }

        let title = string(json["title"]) ?? ""
        let text = PullRequestText(
            hostName: name,
            title: title,
            state: string(json["state"]),
            merged: json["merged"] as? Bool == true || json["merged_at"] is String,
            draft: json["draft"] as? Bool == true,
            author: string((json["user"] as? [String: Any])?["login"])
                ?? string((json["author"] as? [String: Any])?["username"])
                ?? string((json["author"] as? [String: Any])?["display_name"]),
            base: string((json["base"] as? [String: Any])?["ref"]) ?? string(json["target_branch"])
                ?? string(((json["destination"] as? [String: Any])?["branch"] as? [String: Any])?["name"]),
            head: string((json["head"] as? [String: Any])?["ref"]) ?? string(json["source_branch"])
                ?? string(((json["source"] as? [String: Any])?["branch"] as? [String: Any])?["name"]),
            description: string(json["body"]) ?? string(json["description"]),
            files: files,
            totalFiles: int(json["changed_files"]),
            commits: commits,
            reviewComments: reviewComments,
            issueComments: issueComments)
        return .read(title: title, text: text.text(for: pr), via: "\(name), signed in")
    }

    static let contentCommentLimit = PullRequestText.commentLimit

    private static func githubCommits(_ address: String, headers: [String: String]) async -> [PullRequestText.Commit] {
        guard case let .success(value) = await getValue(address, headers: headers, host: .github),
              let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let message = (row["commit"] as? [String: Any])?["message"] as? String else { return nil }
            return PullRequestText.Commit(sha: row["sha"] as? String, message: message)
        }
    }

    /// Review comments carry file and line. Empty when the host gave none.
    private static func githubComments(_ address: String, headers: [String: String],
                                       review: Bool) async -> [PullRequestText.Comment] {
        guard case let .success(value) = await getValue(address, headers: headers, host: .github),
              let rows = value as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let body = row["body"] as? String else { return nil }
            let line = (row["line"] as? NSNumber)?.intValue ?? (row["original_line"] as? NSNumber)?.intValue
            return PullRequestText.Comment(author: (row["user"] as? [String: Any])?["login"] as? String,
                                           path: review ? row["path"] as? String : nil,
                                           line: review ? line : nil, body: body)
        }
    }

    /// The host's reason without the "I couldn't fetch that PR." opening.
    static func contentReason(_ failure: ChangeMapFailure) -> String {
        let opening = "I couldn't fetch that PR. "
        var reason = failure.reason.hasPrefix(opening) ? String(failure.reason.dropFirst(opening.count)) : failure.reason
        if reason.hasSuffix(".") { reason.removeLast() }
        return reason
    }

    // MARK: - HTTP

    private static func getJSON(_ address: String, headers: [String: String],
                                host: PullRequestRef.Host) async -> Result<[String: Any], ChangeMapFailure> {
        switch await getValue(address, headers: headers, host: host) {
        case let .failure(failure): return .failure(failure)
        case let .success(value):
            guard let json = value as? [String: Any] else {
                return .failure(ChangeMapFailure("I couldn't fetch that PR. \(hostName(host))'s answer was not readable."))
            }
            return .success(json)
        }
    }

    private static func getValue(_ address: String, headers: [String: String],
                                 host: PullRequestRef.Host) async -> Result<Any, ChangeMapFailure> {
        let name = hostName(host)
        guard let url = URL(string: address) else {
            return .failure(ChangeMapFailure("I couldn't fetch that PR. Its link did not make a valid address."))
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("Canvas", forHTTPHeaderField: "User-Agent")
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            return .failure(ChangeMapFailure("I couldn't fetch that PR. I couldn't reach \(name)."))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200..<300: break
        case 404: return .failure(ChangeMapFailure("I couldn't fetch that PR. \(name) said it was not found."))
        case 401: return .failure(ChangeMapFailure("I couldn't fetch that PR. \(name) said I need to sign in to see it."))
        case 403, 429: return .failure(ChangeMapFailure("I couldn't fetch that PR. \(name) refused, probably a rate limit."))
        default: return .failure(ChangeMapFailure("I couldn't fetch that PR. \(name) answered with error \(status)."))
        }
        guard let value = try? JSONSerialization.jsonObject(with: data) else {
            return .failure(ChangeMapFailure("I couldn't fetch that PR. \(name)'s answer was not readable."))
        }
        return .success(value)
    }

    /// A GUI app has no PATH, so the usual install places are tried.
    static func githubToken() -> String? {
        let candidates = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
        guard let gh = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              let output = try? ProcessRunner.run(binary: gh, args: ["auth", "token"], idleTimeout: 10,
                                                  readerGrace: 2, label: ChangeMapBuilder.processLabel),
              output.status == 0
        else { return nil }
        let token = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }
}
