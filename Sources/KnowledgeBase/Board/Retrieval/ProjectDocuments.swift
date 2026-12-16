import Base
import Foundation

/// A project's prose documents as retrieval sources: tracked files plus untracked ones under
/// `docs/`, less noise and `.canvasignore` matches. Blocking (spawns `git`): call off the main
/// actor.
public enum ProjectDocuments {
    public static let maximumBytes = 512 * 1_024
    static let extensions: Set<String> = ["md", "mdx", "markdown", "txt", "rst", "adoc"]
    static let bareNames: Set<String> = ["readme", "changelog"]
    static let skippedDirectories: Set<String> = [".build", "node_modules", "Vendor", "third_party"]
    static let licensePrefixes = ["license", "licence", "copying"]
    static let walkLimit = 50_000

    public static func paths(repoPath: String) -> [String] {
        listing(repoPath: repoPath).paths
    }

    struct Listing {
        var paths: [String]
        var ignorePatterns = 0
        var ignored = 0
    }

    /// - Parameter untrackedDocs: whether git's untracked files under `docs/` are listed. Source files are tracked only.
    static func listing(repoPath: String, keep: (String) -> Bool = isDocument,
                        untrackedDocs: Bool = true) -> Listing {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        let tracked = gitListing(root: root, untrackedDocs: untrackedDocs)
        var documents = Set(tracked ?? walk(root: root)).filter(keep)
        var listing = Listing(paths: [])
        let ignore = CanvasIgnore.load(root: root, paths: Array(documents))
        if !ignore.isEmpty {
            let ignored = (tracked == nil ? nil : gitIgnored(root: root))
                ?? documents.filter(ignore.isIgnored)
            let before = documents.count
            documents.subtract(ignored)
            listing.ignorePatterns = ignore.patternCount
            listing.ignored = before - documents.count
        }
        var kept: [String] = []
        for path in documents {
            let url = root.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true, (values.fileSize ?? 0) <= maximumBytes else { continue }
            kept.append(path)
        }
        listing.paths = kept.sorted()
        return listing
    }

    public static func sources(boardID: UUID, repoPath: String,
                               trace: (String) -> Void = { Trace.line($0) }) -> [BoardRetrievalSource] {
        let root = URL(fileURLWithPath: repoPath).standardizedFileURL
        let found = listing(repoPath: repoPath)
        if found.ignorePatterns > 0 {
            trace("board retrieval canvasignore board=\(boardID.uuidString.prefix(8)) "
                  + "patterns=\(found.ignorePatterns) excluded=\(found.ignored)")
        }
        return found.paths.compactMap { path in
            let url = root.appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url) else { return nil }
            let text = String(decoding: data, as: UTF8.self)
            guard text.contains(where: { !$0.isWhitespace }) else { return nil }
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? Date()
            return BoardRetrievalSource(boardID: boardID, sourceID: "doc:\(path)", kind: .doc,
                                        provenance: url.path, title: title(of: text, fileName: url.lastPathComponent),
                                        locator: path, text: text, recordedAt: modified)
        }
    }

    static func title(of text: String, fileName: String) -> String {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("# ") {
                let heading = trimmed.dropFirst(2).trimmingCharacters(in: .whitespaces)
                if !heading.isEmpty { return heading }
            }
        }
        return fileName
    }

    static func isDocument(_ path: String) -> Bool {
        let components = path.split(separator: "/").map(String.init)
        guard let name = components.last, !name.isEmpty else { return false }
        if components.dropLast().contains(where: { skippedDirectories.contains($0) }) { return false }
        if isNoise(name: name, folders: components.dropLast()) { return false }
        let lowered = name.lowercased()
        if licensePrefixes.contains(where: { lowered.hasPrefix($0) }) { return false }
        let ext = (name as NSString).pathExtension.lowercased()
        if ext.isEmpty { return bareNames.contains(lowered) }
        return extensions.contains(ext)
    }

    /// Never indexed, even when committed: exported chat sessions and anything in a hidden or scratch folder.
    static func isNoise<Folders: Sequence>(name: String, folders: Folders) -> Bool where Folders.Element == String {
        if folders.contains(where: { folder in
            folder.hasPrefix(".") || scratchFolders.contains(folder.lowercased())
                || folder.lowercased().contains("scratch")
        }) { return true }
        let lowered = name.lowercased()
        if lowered.hasPrefix("codex-session-") { return true }
        return lowered.hasSuffix(".txt") && lowered.range(of: #"^\d{4}-\d{2}-\d{2}-\d{6}-"#,
                                                         options: .regularExpression) != nil
    }

    static let scratchFolders: Set<String> = ["scratch", "scratchpad", "tmp", "temp"]

    public static func gitListing(root: URL, untrackedDocs includeUntracked: Bool = true) -> [String]? {
        guard let tracked = git(["ls-files", "-z", "--cached"], root: root) else { return nil }
        guard includeUntracked else { return tracked }
        let untrackedDocs = git(["ls-files", "-z", "--others", "--exclude-standard", "--", untrackedFolder],
                                root: root) ?? []
        return tracked + untrackedDocs
    }

    /// Only `.canvasignore` is consulted, so the user's git excludes play no part. Nil when git
    /// fails.
    static func gitIgnored(root: URL) -> Set<String>? {
        let perDirectory = "--exclude-per-directory=\(CanvasIgnore.fileName)"
        guard let tracked = git(["ls-files", "-z", "--cached", "--ignored", perDirectory], root: root),
              let untracked = git(["ls-files", "-z", "--others", "--ignored", perDirectory, "--", untrackedFolder],
                                  root: root) else { return nil }
        return Set(tracked).union(untracked)
    }

    static let untrackedFolder = "docs/"

    public static func git(_ arguments: [String], root: URL) -> [String]? {
        #if os(WASI)
        // No subprocesses on WASI: callers fall back to the Swift matcher and the folder walk.
        return nil
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", root.path] + arguments
        SpawnLog.note(label: "project-documents", binary: "git", args: arguments, directory: root.path)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        // Read to the end before waiting, so a long listing cannot fill the pipe and stall the child.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
        #endif
    }

    static func walk(root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let base = root.path.hasSuffix("/") ? root.path : root.path + "/"
        var paths: [String] = []
        var visited = 0
        while let url = enumerator.nextObject() as? URL {
            visited += 1
            if visited > walkLimit { break }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
            if isDirectory {
                // A folder holding `.git` is another tree. A guarded folder (Desktop, Downloads) is
                // never entered: reading it makes macOS prompt for access. Checked before the
                // `.git` look, which reads inside.
                if skippedDirectories.contains(url.lastPathComponent)
                    || ProtectedFolders.shouldSkip(url.path, root: root.path)
                    || FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
                    enumerator.skipDescendants()
                }
                continue
            }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            paths.append(String(path.dropFirst(base.count)))
        }
        return paths
    }
}
