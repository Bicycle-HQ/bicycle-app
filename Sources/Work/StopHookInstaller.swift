import Base
import Runtime
import KnowledgeBase
import Darwin
import Foundation

/// `~/.claude/settings.json` is the user's real config: merge our entry in, never template it; back up first.
public enum StopHookInstaller {

    /// Test seam: fires between the read and the compare-and-swap check.
    nonisolated(unsafe) public static var testHookBeforeWrite: (() -> Void)?

    public static var hookScriptURL: URL { SupportDirectories.supportDirectory.appendingPathComponent("stop-hook.sh") }
    public static var eventsDirectory: URL { SupportDirectories.supportDirectory.appendingPathComponent("events", isDirectory: true) }
    public static var settingsURL: URL {
        SupportDirectories.home.appendingPathComponent(".claude", isDirectory: true)
            .appendingPathComponent("settings.json")
    }

    private static let marker = ".canvas-mac/stop-hook.sh"

    /// One file per event, published by atomic rename; an appended JSONL log tore lines,
    /// interleaved concurrent writes and lost events to rotation.
    private static let script = """
        #!/bin/sh
        # Installed by Canvas (canvas-mac). Writes one file per Stop event.
        # Safe to delete; Canvas will offer to reinstall it.
        DIR="$HOME/.canvas-mac/events"
        mkdir -p "$DIR" 2>/dev/null || exit 0

        # Write the payload to a temp file, then publish it with an atomic
        # rename. A reader therefore only ever sees whole events, and two
        # sessions finishing at once cannot interleave.
        # The temp name is dot-prefixed so a partially written payload is
        # hidden from the reader; the published name must NOT be, or the event
        # is invisible to a directory scan that skips hidden files.
        TMP=$(mktemp "$DIR/.incoming.XXXXXXXX" 2>/dev/null) || exit 0
        cat > "$TMP" 2>/dev/null
        BASE=$(basename "$TMP")
        mv -f "$TMP" "$DIR/${BASE#.incoming.}.event" 2>/dev/null

        # The payload includes last_assistant_message, so these files hold
        # conversation text. Cap the spool so it cannot grow without bound if
        # Canvas is never run; newest are kept.
        COUNT=$(ls -1 "$DIR"/*.event 2>/dev/null | wc -l)
        if [ "$COUNT" -gt 500 ]; then
          ls -1t "$DIR"/*.event 2>/dev/null | tail -n +501 | while read -r f; do
            rm -f "$f" 2>/dev/null
          done
        fi
        exit 0

        """

    public enum Status: Equatable {
        case installed
        case notInstalled
        case settingsUnreadable(String)
    }

    public enum InstallError: LocalizedError {
        case settingsMissing
        case settingsNotAnObject
        case hooksNotAnObject
        case stopNotAnArray
        case concurrentModification

        public var errorDescription: String? {
            switch self {
            case .settingsMissing:
                return "~/.claude/settings.json does not exist. Run Claude Code once first."
            case .settingsNotAnObject:
                return "~/.claude/settings.json is not a JSON object. Refusing to touch it."
            case .hooksNotAnObject:
                return "The `hooks` key in ~/.claude/settings.json is not an object. Refusing to touch it."
            case .stopNotAnArray:
                return "`hooks.Stop` in ~/.claude/settings.json is not an array. Refusing to touch it."
            case .concurrentModification:
                return "~/.claude/settings.json changed while Bicycle was editing it — "
                     + "another process wrote to it. Nothing was changed; try again."
            }
        }
    }

    // MARK: - Status

    public static func status() -> Status {
        guard FileManager.default.fileExists(atPath: hookScriptURL.path) else { return .notInstalled }
        do {
            let root = try readSettings()
            guard let hooks = root["hooks"] as? [String: Any],
                  let stop = hooks["Stop"] as? [[String: Any]]
            else { return .notInstalled }
            return containsMarker(stop) ? .installed : .notInstalled
        } catch {
            return .settingsUnreadable(error.localizedDescription)
        }
    }

    private static func containsMarker(_ groups: [[String: Any]]) -> Bool {
        groups.contains { group in
            guard let entries = group["hooks"] as? [[String: Any]] else { return false }
            return entries.contains { ($0["command"] as? String)?.contains(marker) == true }
        }
    }

    // MARK: - Manual installation

    /// For people who decline the automatic edit: a concurrent writer's change can be lost in a window no check closes.
    public struct ManualInstructions: Sendable {
        public let settingsPath: String
        public let scriptPath: String
        public let hookJSON: String
        public let steps: String
    }

    public static func manualInstructions() -> ManualInstructions {
        // Serialized, not hand-written: the command value needs escaped quotes.
        let object: [String: Any] = [
            "hooks": [["type": "command", "command": "\"\(hookScriptURL.path)\""]]
        ]
        let entry = String(
            decoding: (try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .withoutEscapingSlashes])) ?? Data(),
            as: UTF8.self
        )
        return ManualInstructions(
            settingsPath: settingsURL.path,
            scriptPath: hookScriptURL.path,
            hookJSON: entry,
            steps: """
                1. Bicycle has written the hook script to:
                     \(hookScriptURL.path)
                   (writing that file is safe — it is ours and nothing else uses it)

                2. Open \(settingsURL.path) in your editor.

                3. Add the object below to the "Stop" array inside "hooks",
                   creating "hooks" or "hooks.Stop" if they are not there yet.
                   Leave every other entry alone.

                4. Save. Bicycle will pick it up within a few seconds.

                Bicycle will not modify settings.json itself while you use this
                route, so no concurrent edit of yours can be overwritten by it.
                """
        )
    }

    public static func prepareForManualInstall() throws {
        try FileManager.default.createDirectory(at: SupportDirectories.supportDirectory, withIntermediateDirectories: true)
        try script.write(to: hookScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScriptURL.path)
        try FileManager.default.createDirectory(at: eventsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Install

    /// Idempotent. Returns the backup's path, if one was taken.
    @discardableResult
    public static func install() throws -> URL? {
        try FileManager.default.createDirectory(at: SupportDirectories.supportDirectory, withIntermediateDirectories: true)
        try script.write(to: hookScriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hookScriptURL.path)
        try FileManager.default.createDirectory(at: eventsDirectory, withIntermediateDirectories: true)

        return try mutate { root in
            var hooks: [String: Any]
            switch root["hooks"] {
            case nil: hooks = [:]
            case let existing as [String: Any]: hooks = existing
            default: throw InstallError.hooksNotAnObject
            }

            var stop: [[String: Any]]
            switch hooks["Stop"] {
            case nil: stop = []
            case let existing as [[String: Any]]: stop = existing
            default: throw InstallError.stopNotAnArray
            }

            if containsMarker(stop) { return false }  // already installed

            stop.append(["hooks": [["type": "command", "command": "\"\(hookScriptURL.path)\""]]])
            hooks["Stop"] = stop
            root["hooks"] = hooks
            return true
        }
    }

    @discardableResult
    public static func uninstall() throws -> URL? {
        return try mutate { root in
            guard var hooks = root["hooks"] as? [String: Any],
                  var stop = hooks["Stop"] as? [[String: Any]],
                  containsMarker(stop)
            else { return false }

            // Remove our entries from every group; dropping only all-Canvas groups left our hook in shared groups.
            stop = stop.compactMap { group -> [String: Any]? in
                guard let entries = group["hooks"] as? [[String: Any]] else { return group }
                let kept = entries.filter { ($0["command"] as? String)?.contains(marker) != true }
                if kept.isEmpty { return nil }          // group existed only for us
                if kept.count == entries.count { return group }  // untouched
                var rewritten = group
                rewritten["hooks"] = kept
                return rewritten
            }
            hooks["Stop"] = stop
            root["hooks"] = hooks
            return true
        }
    }

    /// Newest first. The recovery path for a concurrent edit overwritten in the residual window.
    public static func settingsBackups() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: SupportDirectories.supportDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return files
            .filter { $0.lastPathComponent.hasPrefix("settings.backup.") }
            .sorted { lhs, rhs in
                let l = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let r = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return l > r
            }
    }

    // MARK: - Event log

    /// Surfaced in the UI because these files hold conversation text.
    public static func eventLogSize() -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: eventsDirectory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? []
        return files.reduce(0) { total, url in
            total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    public static func clearEventLog() throws {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: eventsDirectory, includingPropertiesForKeys: nil, options: [])) ?? []
        for url in files { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.createDirectory(at: eventsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - User-facing copy

    /// Uses `SupportDirectories.home`, which respects `homeOverride` in tests.
    public static func abbreviatedPath(_ url: URL) -> String {
        let homePath = SupportDirectories.home.path
        let path = url.path
        if path == homePath { return "~" }
        if path.hasPrefix(homePath + "/") { return "~" + path.dropFirst(homePath.count) }
        return path
    }

    /// Interpolates `eventsDirectory` so the copy cannot drift from the real path.
    /// The off-state copy says the cost: without the Stop event no outcome card is produced.
    public static func detectionExplanation(enabled: Bool) -> String {
        guard enabled else {
            return "Off — Bicycle cannot tell when a session finishes, so work you dispatch runs, ends, and never produces a result card. Nothing else reports that: the card simply does not arrive. Turning this on adds a Stop hook to ~/.claude/settings.json (backed up first) and starts writing captured events to disk. If you would rather Bicycle never wrote to that file, set it up manually instead — same result, no automatic edit."
        }
        let eventsPath = abbreviatedPath(eventsDirectory)
        return "A Stop hook in ~/.claude/settings.json writes one file per finished turn into \(eventsPath). Bicycle matches each of those to the work it dispatched, which is how an outcome card gets written at all. The hook runs for every session on this Mac, and the payload includes conversation text. For briefs Bicycle itself dispatched, that turn's transcript window is read and sent to a local `claude -p` run on this machine — this runs under your own Claude login, like typing `claude -p` yourself, and is bounded by a timeout rather than a dollar cap."
    }

    // MARK: - Concurrency-safe mutation

    public static var lockURL: URL { SupportDirectories.supportDirectory.appendingPathComponent("settings.lock") }

    private static func withLock<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: SupportDirectories.supportDirectory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: lockURL.path) {
            FileManager.default.createFile(atPath: lockURL.path, contents: Data())
        }
        let fd = open(lockURL.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { return try body() }  // lock is best-effort, never fatal
        defer { flock(fd, LOCK_UN); close(fd) }
        _ = flock(fd, LOCK_EX)
        return try body()
    }

    /// Test seam: fires in the window a check-then-write cannot close.
    nonisolated(unsafe) public static var testHookAfterValidation: (() -> Void)?

    /// Each retry re-reads and re-transforms current bytes; rewriting the stale copy would lose the edit.
    private static let maxMergeAttempts = 3

    /// settings.json has no lock protocol, so an edit between the final read and the rename is lost.
    /// flock, re-read, merge-retry, backup and atomic temp+fsync+rename narrow that window; a crash never truncates.
    private static func mutate(_ transform: (inout [String: Any]) throws -> Bool) throws -> URL? {
        var lastError: Error?
        for _ in 0..<maxMergeAttempts {
            do {
                return try attemptMutate(transform)
            } catch InstallError.concurrentModification {
                lastError = InstallError.concurrentModification
                continue    // re-read and re-apply against the newer content
            }
        }
        throw lastError ?? InstallError.concurrentModification
    }

    private static func attemptMutate(_ transform: (inout [String: Any]) throws -> Bool) throws -> URL? {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            throw InstallError.settingsMissing
        }

        let fd = open(settingsURL.path, O_RDONLY)
        guard fd >= 0 else { throw InstallError.settingsMissing }
        defer { close(fd) }
        _ = flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }

        let before = try readAll(fd)
        guard var root = try JSONSerialization.jsonObject(with: before) as? [String: Any] else {
            throw InstallError.settingsNotAnObject
        }
        guard try transform(&root) else { return nil }   // nothing to do

        testHookBeforeWrite?()

        // Expensive steps run before the final check, so the window is a comparison and a rename.
        let data = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        let staged = try stageDurably(data)
        let backupURL: URL
        do {
            backupURL = try backup(bytes: before)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }

        testHookAfterValidation?()

        guard (try? Data(contentsOf: settingsURL)) == before else {
            try? FileManager.default.removeItem(at: staged)
            throw InstallError.concurrentModification
        }

        do {
            _ = try FileManager.default.replaceItemAt(settingsURL, withItemAt: staged)
        } catch {
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
        return backupURL
    }

    /// Never truncate the live file: an interrupted write would empty the user's settings.
    private static func stageDurably(_ data: Data) throws -> URL {
        // Keep the original mode; a new file would get the umask.
        let originalAttributes = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
        let temp = settingsURL.deletingLastPathComponent()
            .appendingPathComponent(".canvas-settings.\(UUID().uuidString).tmp")

        guard FileManager.default.createFile(atPath: temp.path, contents: nil) else {
            throw InstallError.concurrentModification
        }
        let fd = open(temp.path, O_WRONLY)
        guard fd >= 0 else {
            try? FileManager.default.removeItem(at: temp)
            throw InstallError.concurrentModification
        }
        do {
            try data.withUnsafeBytes { raw in
                var written = 0
                let base = raw.bindMemory(to: UInt8.self).baseAddress!
                while written < raw.count {
                    let n = pwrite(fd, base + written, raw.count - written, off_t(written))
                    if n < 0 { if errno == EINTR { continue }; throw InstallError.concurrentModification }
                    written += n
                }
            }
            // Durable before visible, or a crash after the rename can surface an empty file.
            guard fsync(fd) == 0 else { throw InstallError.concurrentModification }
        } catch {
            close(fd)
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
        close(fd)

        // Before the rename, so the file is never briefly world-readable.
        if let original = originalAttributes {
            var carried: [FileAttributeKey: Any] = [:]
            if let mode = original[.posixPermissions] { carried[.posixPermissions] = mode }
            if let owner = original[.ownerAccountID] { carried[.ownerAccountID] = owner }
            if let group = original[.groupOwnerAccountID] { carried[.groupOwnerAccountID] = group }
            if !carried.isEmpty {
                try? FileManager.default.setAttributes(carried, ofItemAtPath: temp.path)
            }
        }
        return temp
    }

    private static func readAll(_ fd: Int32) throws -> Data {
        var out = Data()
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = buffer.withUnsafeMutableBytes { pread(fd, $0.baseAddress, $0.count, offset) }
            if n < 0 { if errno == EINTR { continue }; throw InstallError.settingsMissing }
            if n == 0 { break }
            out.append(contentsOf: buffer[0..<n])
            offset += off_t(n)
        }
        return out
    }

    // MARK: - settings.json I/O

    private static func readSettings() throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: settingsURL.path) else {
            throw InstallError.settingsMissing
        }
        let data = try Data(contentsOf: settingsURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InstallError.settingsNotAnObject
        }
        return root
    }

    /// Takes the observed bytes; re-reading would reopen the window the caller closed.
    @discardableResult
    private static func backup(bytes: Data) throws -> URL {
        try FileManager.default.createDirectory(at: SupportDirectories.supportDirectory, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dest = SupportDirectories.supportDirectory.appendingPathComponent("settings.backup.\(stamp).json")
        try bytes.write(to: dest, options: .atomic)
        // At least as private as the original.
        let mode = (try? FileManager.default.attributesOfItem(atPath: settingsURL.path)[.posixPermissions] as? NSNumber) ?? nil
        try? FileManager.default.setAttributes(
            [.posixPermissions: mode ?? NSNumber(value: 0o600)], ofItemAtPath: dest.path)
        return dest
    }
}
