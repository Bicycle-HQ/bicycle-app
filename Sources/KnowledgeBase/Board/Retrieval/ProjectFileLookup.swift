import Foundation

/// Includes untracked, non-ignored files. A token with an extension or slash matches a path suffix;
/// else up to four joined words match a name. Longest wins; a tie matches nothing. Blocking: spawns
/// `git`.
public enum ProjectFileLookup {

    public static let listingLifetime: TimeInterval = 30
    static let minimumNameLength = 4

    /// `byWords`: whether spoken words may name the file, or only a token with an extension or slash.
    public static func resolve(_ text: String, repoPath: String, byWords: Bool = true) -> String? {
        guard let relative = match(text, in: paths(repoPath: repoPath), byWords: byWords) else { return nil }
        return URL(fileURLWithPath: repoPath).standardizedFileURL.appendingPathComponent(relative).path
    }

    /// False when not a git work tree.
    public static func hasUncommittedChanges(repoPath: String) -> Bool {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        guard let status = ProjectDocuments.git(["status", "--porcelain", "-z"], root: root)
        else { return false }
        return status.contains { !$0.isEmpty }
    }

    /// 0 when git does not answer. Counts a change run's own commits.
    public static func commitCount(repoPath: String, since start: String) -> Int {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        guard let lines = ProjectDocuments.git(["rev-list", "--count", "\(start)..HEAD"], root: root),
              let first = lines.first else { return 0 }
        return Int(first.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    /// The first of `entryNames` the folder holds, else its shortest source path. Nil when the folder lists no file.
    public static func entryFile(in folder: String, repoPath: String) -> String? {
        let repo = URL(fileURLWithPath: repoPath).standardizedFileURL.path
        let root = URL(fileURLWithPath: folder).standardizedFileURL
        guard root.path == repo || root.path.hasPrefix(repo + "/") else { return nil }
        let prefix = root.path == repo ? "" : String(root.path.dropFirst(repo.count + 1)) + "/"
        let listed = paths(repoPath: repo).filter { $0.hasPrefix(prefix) }.map { String($0.dropFirst(prefix.count)) }
        guard !listed.isEmpty else { return nil }
        let lowered = Dictionary(listed.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        let entry = entryNames.lazy.compactMap { lowered[$0] }.first
            ?? listed.filter { ProjectCode.isCode($0) }.min { ($0.count, $0) < ($1.count, $1) }
            ?? listed.min { ($0.count, $0) < ($1.count, $1) }
        return entry.map { root.appendingPathComponent($0).path }
    }

    static let entryNames = [
        "index.html", "src/main.tsx", "src/main.ts", "src/main.jsx", "src/main.js", "src/app.tsx", "src/app.jsx",
        "src/app.vue", "src/index.tsx", "src/index.ts", "src/index.js", "app/page.tsx", "pages/index.tsx",
        "main.py", "app.py", "main.go", "src/main.rs", "package.json", "readme.md",
    ]

    // MARK: - The listing

    private static let cache = ListingCache()

    public static func paths(repoPath: String) -> [String] {
        let key = URL(fileURLWithPath: repoPath).standardizedFileURL.path
        if let cached = cache.paths(for: key, maxAge: listingLifetime) { return cached }
        let root = URL(fileURLWithPath: key)
        var listed = ProjectDocuments.listing(repoPath: key, keep: { ProjectDocuments.isDocument($0) || ProjectCode.isCode($0) },
                                              untrackedDocs: true).paths
        let untracked = (ProjectDocuments.git(["ls-files", "-z", "--others", "--exclude-standard"], root: root) ?? [])
            .filter { !$0.isEmpty && (ProjectCode.isCode($0) || ProjectDocuments.isDocument($0)) }
        listed = Array(Set(listed).union(untracked)).sorted()
        cache.store(listed, for: key)
        return listed
    }

    // MARK: - Matching

    public static func match(_ text: String, in paths: [String], byWords: Bool = true) -> String? {
        for token in explicitTokens(text) {
            let hits = paths.filter { path in
                let lower = path.lowercased()
                return lower == token || lower.hasSuffix("/" + token)
            }
            if hits.count == 1 { return hits[0] }
            if hits.count > 1 { return nil }
        }
        guard byWords else { return nil }
        let words = spokenWords(text)
        guard !words.isEmpty else { return nil }
        var runs: [String: Int] = [:]
        for start in words.indices {
            for length in 1...4 where start + length <= words.count {
                let run = Array(words[start..<(start + length)])
                guard run.contains(where: { !stopWords.contains($0) }) else { continue }
                let joined = run.joined()
                guard joined.count >= minimumNameLength else { continue }
                runs[joined] = max(runs[joined] ?? 0, length)
            }
        }
        let singles = distinctiveWords(text)
        var best: (score: Int, paths: [String]) = (0, [])
        for path in paths {
            let key = nameKey(path)
            guard let length = runs[key] else { continue }
            // One common word names a file only when marked as one ("the mock up file" opened Board.swift).
            if length == 1, !singles.contains(key) { continue }
            let score = key.count * 10 + length
            if score > best.score { best = (score, [path]) } else if score == best.score { best.paths.append(path) }
        }
        if best.paths.count == 1 { return best.paths[0] }
        // Two files of one name: a folder the words also name picks one.
        let named = best.paths.filter { path in
            let folders = path.lowercased().split(separator: "/").dropLast().map { $0.filter { $0.isLetter || $0.isNumber } }
            return folders.contains { folder in runs[String(folder)] != nil }
        }
        return named.count == 1 ? named[0] : nil
    }

    /// Before "file"/"code"/"source"/"implementation", after "called"/"named", camel-cased, or containing a digit.
    static func distinctiveWords(_ text: String) -> Set<String> {
        let words = spokenWords(text)
        let nouns: Set<String> = ["file", "code", "source", "implementation"]
        var singles: Set<String> = []
        for (index, word) in words.enumerated() where !stopWords.contains(word) {
            let next = index + 1 < words.count ? words[index + 1] : nil
            let previous = index > 0 ? words[index - 1] : nil
            if next.map(nouns.contains) == true || previous == "called" || previous == "named"
                || word.contains(where: \.isNumber) {
                singles.insert(word)
            }
        }
        for raw in text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) where
            raw.dropFirst().contains(where: \.isUppercase) && raw.contains(where: \.isLowercase) {
            singles.insert(raw.lowercased())
        }
        return singles
    }

    /// "decide rules dot swift" reads as "decide rules.swift".
    static func explicitTokens(_ text: String) -> [String] {
        let joined = text.lowercased().replacingOccurrences(of: " dot ", with: ".")
        return joined.split(whereSeparator: \.isWhitespace).compactMap { raw in
            let token = raw.trimmingCharacters(in: CharacterSet(charactersIn: "\"'`“”‘’,;:!?()[]{}<>"))
                .trimmingCharacters(in: CharacterSet(charactersIn: "./"))
            guard token.count >= 3, token.contains(".") || token.contains("/") else { return nil }
            return token
        }
    }

    /// A spoken extension ("dot swift") stays a word of its own.
    static func spokenWords(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    static func nameKey(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        let stem = (name as NSString).deletingPathExtension
        return (stem.isEmpty ? name : stem).lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static let stopWords: Set<String> = [
        "the", "a", "an", "me", "show", "open", "bring", "pull", "up", "file", "files", "code", "source", "of",
        "for", "in", "please", "can", "you", "this", "that", "called", "named", "let", "lets", "see", "look",
        "at", "to", "it", "its", "our", "my", "and", "on", "with", "is", "dot", "again", "implementation",
        "diff", "changes", "i", "we", "what", "now",
    ]

    private final class ListingCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (paths: [String], at: Date)] = [:]

        func paths(for key: String, maxAge: TimeInterval) -> [String]? {
            lock.withLock {
                guard let entry = entries[key], Date().timeIntervalSince(entry.at) < maxAge else { return nil }
                return entry.paths
            }
        }

        func store(_ paths: [String], for key: String) {
            lock.withLock { entries[key] = (paths, Date()) }
        }
    }
}
