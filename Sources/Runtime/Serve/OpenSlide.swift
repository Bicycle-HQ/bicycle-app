import CoreServices
import Foundation

public struct OpenSlideProject: Sendable, Equatable {
    public let folder: URL
    public let devCommand: String

    public static let corePackage = "@open-slide/core"

    /// nil when package.json lacks "@open-slide/core" or a "dev" script; then the agent must give a command.
    public static func detect(folder: URL) -> OpenSlideProject? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("package.json")),
              let package = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        let declared = ["dependencies", "devDependencies"].contains {
            (package[$0] as? [String: Any])?[corePackage] != nil
        }
        guard declared,
              let dev = (package["scripts"] as? [String: Any])?["dev"] as? String,
              !dev.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        return OpenSlideProject(folder: folder, devCommand: devCommand(in: folder))
    }

    private static func devCommand(in folder: URL) -> String {
        let has = { (name: String) in
            FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path)
        }
        if has("pnpm-lock.yaml") { return "pnpm dev" }
        if has("yarn.lock") { return "yarn dev" }
        if has("bun.lockb") || has("bun.lock") { return "bun run dev" }
        return "npm run dev"
    }
}

public struct SlideComment: Sendable, Equatable {
    /// Relative to the deck folder.
    public let file: String
    /// 1-based.
    public let line: Int
    public let text: String
}

/// Marker format from open-slide `packages/core/src/editing/comments.ts`; a plain `@slide-comment` in a code comment is not a marker.
public enum SlideCommentScanner {
    public static let marker = "@slide-comment"

    static let extensions: Set<String> = ["tsx", "ts", "jsx", "js", "mdx", "md"]
    static let skippedDirectories: Set<String> = ["node_modules", ".git", "dist"]

    /// open-slide's own MARKER_RE.
    private static let pattern = try! NSRegularExpression(
        pattern: #"\{/\*\s*@slide-comment\s+id="(c-[a-f0-9]+)"\s+ts="([^"]+)"\s+text="([A-Za-z0-9_-]+={0,2})"\s*\*/\}"#)

    public static func scan(_ folder: URL) -> [SlideComment] {
        let root = folder.resolvingSymlinksInPath().standardizedFileURL
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]) else { return [] }
        var found: [SlideComment] = []
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values?.isDirectory == true {
                if skippedDirectories.contains(url.lastPathComponent) { walker.skipDescendants() }
                continue
            }
            guard values?.isRegularFile == true,
                  extensions.contains(url.pathExtension.lowercased()),
                  let source = try? String(contentsOf: url, encoding: .utf8),
                  source.contains(marker)
            else { continue }
            let file = relativePath(of: url, under: root)
            found += comments(in: source).map { SlideComment(file: file, line: $0.line, text: $0.note) }
        }
        return found.sorted { ($0.file, $0.line) < ($1.file, $1.line) }
    }

    /// First marker per line, as open-slide reads them.
    static func comments(in source: String) -> [(line: Int, note: String)] {
        var result: [(line: Int, note: String)] = []
        for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
        where line.contains(marker) {
            let text = String(line)
            let range = NSRange(text.startIndex..., in: text)
            guard let match = pattern.firstMatch(in: text, range: range),
                  let encoded = Range(match.range(at: 3), in: text),
                  let note = decodeNote(String(text[encoded]))
            else { continue }
            result.append((index + 1, note))
        }
        return result
    }

    static func decodeNote(_ encoded: String) -> String? {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 = base64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return nil }
        return payload["note"] as? String
    }

    private static func relativePath(of url: URL, under root: URL) -> String {
        let base = root.pathComponents
        let parts = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard parts.starts(with: base) else { return url.lastPathComponent }
        return parts.dropFirst(base.count).joined(separator: "/")
    }
}

public final class SlideCommentWatcher: @unchecked Sendable {
    private let folder: URL
    private let realRoot: String
    private let onChange: @Sendable ([SlideComment]) -> Void
    private let queue = DispatchQueue(label: "canvas.open-slide.comment-watcher")
    private let onQueue = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    /// `onChange` runs on the watcher's private queue.
    public init(folder: URL, onChange: @escaping @Sendable ([SlideComment]) -> Void) {
        self.folder = folder
        self.realRoot = Self.realPath(folder)
        self.onChange = onChange
        queue.setSpecific(key: onQueue, value: true)
    }

    deinit { stop() }

    public func start() {
        lock.lock(); defer { lock.unlock() }
        guard stream == nil else { return }
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watcher = Unmanaged<SlideCommentWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            let changed = (0..<count).map { String(cString: list[$0]) }
            watcher.burst(changed)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, [folder.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            return
        }
        stream = created
    }

    /// When it returns, `onChange` is not running and will not run again.
    public func stop() {
        lock.lock()
        let current = stream
        stream = nil
        lock.unlock()
        guard let current else { return }
        let teardown = {
            FSEventStreamStop(current)
            FSEventStreamInvalidate(current)
            FSEventStreamRelease(current)
        }
        if DispatchQueue.getSpecific(key: onQueue) == true { teardown() } else { queue.sync(execute: teardown) }
    }

    /// A burst that only touched node_modules, .git or dist (an install, a build) is ignored.
    private func burst(_ paths: [String]) {
        guard paths.contains(where: { Self.isRelevant($0, root: realRoot) }) else { return }
        onChange(SlideCommentScanner.scan(folder))
    }

    /// Only components below the root count, so a deck under a folder named dist still reports.
    static func isRelevant(_ path: String, root: String) -> Bool {
        let base = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(base) else { return true }
        return !path.dropFirst(base.count).split(separator: "/").contains {
            SlideCommentScanner.skippedDirectories.contains(String($0))
        }
    }

    /// As FSEvents reports it (/private/var, not /var).
    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
