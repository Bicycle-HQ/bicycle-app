import CoreServices
import Foundation

/// Ignores build output, `.git/objects` and `index.lock` churn; a `MustScanSubDirs` event always fires.
final class FolderWatcher: @unchecked Sendable {
    private let roots: [String]
    private let gitDirs: [String]
    private let onChange: @Sendable () -> Void
    private let queue = DispatchQueue(label: "canvas.files-panel.watcher")
    private let onQueue = DispatchSpecificKey<Bool>()
    private let lock = NSLock()
    private var stream: FSEventStreamRef?

    static let ignoredComponents: Set<String> = [".build", "node_modules", "DerivedData"]

    /// `gitDir`/`commonDir` may lie outside `folder` for a linked worktree.
    init(folder: String, gitDir: String?, commonDir: String?, onChange: @escaping @Sendable () -> Void) {
        var roots = [folder]
        var gits: [String] = []
        for dir in [gitDir, commonDir].compactMap({ $0 }) {
            let real = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
            gits.append(real)
            if !real.hasPrefix(folder + "/") { roots.append(real) }
        }
        self.roots = Array(Set(roots))
        self.gitDirs = gits
        self.onChange = onChange
        queue.setSpecific(key: onQueue, value: true)
    }

    deinit { stop() }

    func start() {
        lock.lock(); defer { lock.unlock() }
        guard stream == nil else { return }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
            var rescan = false
            var changed: [String] = []
            for i in 0..<count {
                if flags[i] & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 { rescan = true }
                changed.append(String(cString: list[i]))
            }
            if rescan || changed.contains(where: watcher.isRelevant) { watcher.onChange() }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault, callback, &context, roots as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.2, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created); FSEventStreamRelease(created); return
        }
        stream = created
    }

    /// When it returns, `onChange` is not running and will not run again.
    func stop() {
        lock.lock()
        let current = stream
        stream = nil
        lock.unlock()
        guard let current else { return }
        let teardown = {
            FSEventStreamStop(current); FSEventStreamInvalidate(current); FSEventStreamRelease(current)
        }
        if DispatchQueue.getSpecific(key: onQueue) == true { teardown() } else { queue.sync(execute: teardown) }
    }

    private func isRelevant(_ path: String) -> Bool {
        if path.hasSuffix(".lock") { return false }
        for dir in gitDirs where path == dir || path.hasPrefix(dir + "/") {
            let rest = path.dropFirst(dir.count + 1)
            return rest == "HEAD" || rest == "index" || rest.hasPrefix("refs/") || rest == "packed-refs"
        }
        let parts = path.split(separator: "/")
        if let git = parts.firstIndex(of: ".git") {
            let rest = parts[(git + 1)...]
            guard let first = rest.first else { return false }
            return first == "HEAD" || first == "index" || first == "refs"
        }
        return !parts.contains { Self.ignoredComponents.contains(String($0)) }
    }
}
