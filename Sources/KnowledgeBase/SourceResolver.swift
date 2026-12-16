import Foundation

/// The one gate for a model-supplied `source`: unchanged if it verifies against this repo, else
/// `"inferred"`; a plausible fabricated citation is worse than none. Spawns no process.
public enum SourceResolver {

    /// A fixed sentinel, so "could not verify" is distinguishable from any real path or sha.
    public static let inferred = "inferred"

    /// `source` is returned byte-for-byte on success. `knownCommits` skip the object-store lookup.
    public static func resolve(
        _ source: String,
        repoRoot: URL,
        commonDir: URL?,
        knownCommits: Set<String>,
        walkShortfall: GitObjectReader.Shortfall?
    ) -> String {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return inferred }

        if looksLikeCommitSHA(trimmed) {
            guard isVerifiedCommit(trimmed, commonDir: commonDir, knownCommits: knownCommits) else {
                return inferred
            }
            return source
        }

        guard isVerifiedFile(trimmed, repoRoot: repoRoot) else {
            return inferred
        }
        return source
    }

    // MARK: - Classification

    /// A shape test only; `objectType` matches only full 40-char shas, so shorter ones become `inferred`.
    private static func looksLikeCommitSHA(_ text: String) -> Bool {
        text.count >= 7 && text.allSatisfy { $0.isHexDigit }
    }

    // MARK: - COMMIT verification

    private static func isVerifiedCommit(
        _ sha: String,
        commonDir: URL?,
        knownCommits: Set<String>
    ) -> Bool {
        let lowered = sha.lowercased()
        if knownCommits.contains(lowered) || knownCommits.contains(sha) {
            return true
        }
        guard let commonDir else { return false }
        return GitObjectReader.objectType(sha: sha, commonDir: commonDir) == .commit
    }

    // MARK: - FILE verification

    private static func isVerifiedFile(_ text: String, repoRoot: URL) -> Bool {
        let pathText = strippingLineSuffix(text)
        guard !pathText.isEmpty else { return false }

        let candidate = pathText.hasPrefix("/")
            ? URL(fileURLWithPath: pathText)
            : repoRoot.appendingPathComponent(pathText)

        let canonicalCandidate = candidate.standardizedFileURL.resolvingSymlinksInPath()
        let canonicalRoot = repoRoot.standardizedFileURL.resolvingSymlinksInPath()

        guard FileManager.default.fileExists(atPath: canonicalCandidate.path) else {
            return false
        }
        return isContained(canonicalCandidate, within: canonicalRoot)
    }

    /// Only digits after the LAST colon count; anything else resolves as a literal path.
    private static func strippingLineSuffix(_ path: String) -> String {
        guard let colonIndex = path.lastIndex(of: ":") else { return path }
        let suffix = path[path.index(after: colonIndex)...]
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber) else { return path }
        return String(path[path.startIndex..<colonIndex])
    }

    /// Compares path components, not strings: `/repo-extra` is not inside `/repo`. Both sides are already resolved.
    private static func isContained(_ candidate: URL, within root: URL) -> Bool {
        let rootComponents = root.pathComponents
        let candidateComponents = candidate.pathComponents
        guard candidateComponents.count >= rootComponents.count else { return false }
        return Array(candidateComponents.prefix(rootComponents.count)) == rootComponents
    }
}
