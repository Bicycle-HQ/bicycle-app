import Foundation

/// What a model is told about a repository: README, tracked files and recent commits. With neither
/// README nor history, `read` throws.
public struct RepoContext: Sendable, Equatable {
    public let repoPath: String
    public let repoRoot: URL
    /// `nil` when not a git repository; a README alone is still a valid context.
    public let commonDir: URL?
    public let readme: Readme?
    public let files: [String]
    /// Newest first. Empty with no repo, no commits, or an unreadable first object (see `shortfall`).
    public let commits: [GitObjectReader.CommitRecord]
    /// `nil` when not cut short, including a history under the limit.
    public let shortfall: GitObjectReader.Shortfall?

    public init(
        repoPath: String,
        repoRoot: URL,
        commonDir: URL?,
        readme: Readme?,
        files: [String],
        commits: [GitObjectReader.CommitRecord],
        shortfall: GitObjectReader.Shortfall?
    ) {
        self.repoPath = repoPath
        self.repoRoot = repoRoot
        self.commonDir = commonDir
        self.readme = readme
        self.files = files
        self.commits = commits
        self.shortfall = shortfall
    }

    /// Capped so a huge generated README cannot become the whole prompt; `omittedCharacters` makes any cut explicit.
    public struct Readme: Sendable, Equatable {
        public let path: String
        /// Decoded lossily so invalid bytes do not fail the whole context.
        public let text: String
        public let omittedCharacters: Int

        public init(path: String, text: String, omittedCharacters: Int) {
            self.path = path
            self.text = text
            self.omittedCharacters = omittedCharacters
        }
    }
}

public enum RepoContextError: Error, Sendable, Equatable, LocalizedError {
    case noReadmeAndNoHistory

    public var errorDescription: String? {
        switch self {
        case .noReadmeAndNoHistory:
            return "repository has neither a README nor any readable commit history"
        }
    }
}

public enum RepoContextReader {

    /// First present wins.
    public static let readmeCandidates = ["README.md", "README", "README.txt", "readme.md"]

    public static let readmeCeiling = 100_000

    public static let defaultCommitLimit = 12

    /// For non-git folders only; a file at `repoRoot` is depth 1.
    private static let maxFileListingDepth = 6

    /// For non-git folders only.
    private static let maxFileListingCount = 2_000

    /// By name, not by dot-prefix: other dotfiles stay in the listing.
    private static let skippedDirectoryNames: Set<String> = [".git", ".build", "node_modules"]

    /// Throws only when there is neither README nor history; other gaps are recorded in the context.
    public static func read(repoPath: String, commitLimit: Int = defaultCommitLimit) throws -> RepoContext {
        let repoRoot = URL(fileURLWithPath: repoPath).standardizedFileURL
        let readme = readReadme(repoRoot: repoRoot)
        let files = listFiles(repoRoot: repoRoot)
        let commonDir = GitObjectReader.commonDir(forRepoAt: repoRoot)

        var commits: [GitObjectReader.CommitRecord] = []
        var shortfall: GitObjectReader.Shortfall?
        if let commonDir, let head = GitObjectReader.headCommit(commonDir: commonDir) {
            let walked = GitObjectReader.walk(from: head, commonDir: commonDir, limit: commitLimit)
            commits = walked.commits
            shortfall = walked.shortfall
        }

        guard readme != nil || !commits.isEmpty else {
            throw RepoContextError.noReadmeAndNoHistory
        }

        return RepoContext(
            repoPath: repoPath,
            repoRoot: repoRoot,
            commonDir: commonDir,
            readme: readme,
            files: files,
            commits: commits,
            shortfall: shortfall
        )
    }

    // MARK: - README

    private static func readReadme(repoRoot: URL) -> RepoContext.Readme? {
        for name in readmeCandidates {
            let url = repoRoot.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue
            else { continue }
            guard let data = try? Data(contentsOf: url) else { continue }

            let full = String(decoding: data, as: UTF8.self)
            guard full.count > readmeCeiling else {
                return RepoContext.Readme(path: name, text: full, omittedCharacters: 0)
            }
            let truncated = String(full.prefix(readmeCeiling))
            let omitted = full.count - readmeCeiling
            return RepoContext.Readme(path: name, text: truncated, omittedCharacters: omitted)
        }
        return nil
    }

    // MARK: - File listing

    /// Git-tracked files first, so ignored folders cannot crowd them out.
    private static func listFiles(repoRoot: URL) -> [String] {
        if let tracked = ProjectDocuments.gitListing(root: repoRoot, untrackedDocs: false) {
            return tracked.sorted()
        }
        return walkFiles(repoRoot: repoRoot)
    }

    /// Files deeper than `depth` count toward their `depth`-level folder.
    public static func folderSummary(_ paths: [String], depth: Int = 2) -> [String] {
        var groups: [String: [String: Int]] = [:]
        for path in paths {
            let parts = path.split(separator: "/").map(String.init)
            let folder = parts.count <= 1 ? "./" : parts.dropLast().prefix(depth).joined(separator: "/") + "/"
            let ext = (parts.last.map { ($0 as NSString).pathExtension.lowercased() }).flatMap { $0.isEmpty ? nil : $0 } ?? "other"
            groups[folder, default: [:]][ext, default: 0] += 1
        }
        return groups.keys.sorted().map { folder in
            let kinds = groups[folder]!
            let total = kinds.values.reduce(0, +)
            let list = kinds.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
                .map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            return "\(folder) — \(total) file\(total == 1 ? "" : "s") (\(list))"
        }
    }

    private static func walkFiles(repoRoot: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: repoRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ) else {
            return []
        }

        let rootDepth = repoRoot.standardizedFileURL.pathComponents.count
        let rootPath = repoRoot.standardizedFileURL.path
        var files: [String] = []

        for case let url as URL in enumerator {
            let standardized = url.standardizedFileURL
            let name = standardized.lastPathComponent
            let isDirectory = (try? standardized.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            let depth = standardized.pathComponents.count - rootDepth

            if isDirectory {
                if skippedDirectoryNames.contains(name) || depth >= maxFileListingDepth {
                    enumerator.skipDescendants()
                }
                continue
            }

            guard depth <= maxFileListingDepth else { continue }

            let path = standardized.path
            let relative = path.hasPrefix(rootPath + "/") ? String(path.dropFirst(rootPath.count + 1)) : path
            files.append(relative)

            if files.count >= maxFileListingCount { break }
        }

        return files.sorted()
    }
}
