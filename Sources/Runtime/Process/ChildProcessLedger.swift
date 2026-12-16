import Base
import Darwin
import Foundation

/// An on-disk record of every child Canvas starts, so a crashed Canvas does not leave children
/// running. `reapOrphans()` signals only children whose recorded executable still matches.
public enum ChildProcessLedger {
    struct Entry: Codable {
        var pid: Int32
        var group: Bool
        var path: String
    }

    struct File: Codable {
        var ownerPath: String
        var children: [Entry]
    }

    private struct Live {
        var entry: Entry
        var terminate: (() -> Void)?
        var label: String?
    }

    /// Called off the main thread; the privacy-prompt watcher starts on the first child and stops after the last.
    nonisolated(unsafe) public static var onCountChanged: (@Sendable (Int) -> Void)?

    public static func liveLabels() -> [pid_t: String] {
        lock.withLock { live.mapValues { $0.label ?? URL(fileURLWithPath: $0.entry.path).lastPathComponent } }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var live: [Int32: Live] = [:]
    /// Set at quit so an agent run recorded after quit is stopped at once.
    nonisolated(unsafe) private static var quitting = false

    static let reapGrace: TimeInterval = 1.5

    static var folder: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Canvas/children", isDirectory: true)
    }

    /// A child recorded with `terminate` is an agent run that `stopRuns()` stops at quit.
    public static func record(pid: pid_t, leadsGroup: Bool, terminate: (() -> Void)? = nil,
                              label: String? = nil) {
        guard pid > 0, let path = executablePath(of: pid) else { return }
        let (count, late) = lock.withLock {
            live[pid] = Live(entry: Entry(pid: pid, group: leadsGroup, path: path), terminate: terminate,
                             label: label)
            save()
            return (live.count, quitting && terminate != nil)
        }
        onCountChanged?(count)
        if late {
            terminate?()
            if leadsGroup { kill(-pid, SIGTERM) }
            Trace.line("child pid=\(pid) \(URL(fileURLWithPath: path).lastPathComponent) label=\(label ?? "-")"
                       + " started after quit, stopped")
        }
    }

    public static func remove(pid: pid_t) {
        let count: Int? = lock.withLock {
            guard live.removeValue(forKey: pid) != nil else { return nil }
            save()
            return live.count
        }
        if let count { onCountChanged?(count) }
    }

    /// Records stay until each run returns; any that outlive this process are reaped at next launch.
    public static func stopRuns() {
        let runs = lock.withLock {
            quitting = true
            return live.values.filter { $0.terminate != nil }
        }
        for run in runs {
            run.terminate?()
            if run.entry.group { kill(-run.entry.pid, SIGTERM) }
            Trace.line("child pid=\(run.entry.pid) \(URL(fileURLWithPath: run.entry.path).lastPathComponent) stopped at quit")
        }
    }

    public static func reapOrphans() {
        guard let folder,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let me = getpid()
        var signalled: [Entry] = []
        for name in names where name.hasSuffix(".json") {
            let url = folder.appendingPathComponent(name)
            guard let owner = Int32(name.dropLast(5)) else { continue }
            let file = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(File.self, from: $0) }
            // A live owner running the recorded Canvas executable is another copy of Canvas.
            if owner != me, let file, executablePath(of: owner) == file.ownerPath { continue }
            for entry in file?.children ?? [] where executablePath(of: entry.pid) == entry.path {
                let leads = entry.group && getpgid(entry.pid) == entry.pid
                kill(leads ? -entry.pid : entry.pid, SIGTERM)
                Trace.line("child pid=\(entry.pid) \(URL(fileURLWithPath: entry.path).lastPathComponent) "
                    + "left by an earlier Canvas, SIGTERM\(leads ? " to its group" : "")")
                signalled.append(entry)
            }
            try? FileManager.default.removeItem(at: url)
        }
        guard !signalled.isEmpty else { return }
        let deadline = Date().addingTimeInterval(reapGrace)
        var remaining = signalled
        while !remaining.isEmpty, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
            remaining.removeAll { executablePath(of: $0.pid) != $0.path }
        }
        for entry in remaining {
            let leads = entry.group && getpgid(entry.pid) == entry.pid
            kill(leads ? -entry.pid : entry.pid, SIGKILL)
            Trace.line("child pid=\(entry.pid) \(URL(fileURLWithPath: entry.path).lastPathComponent) ignored SIGTERM, SIGKILL")
        }
    }

    public static func parent(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    public static func executablePath(of pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }

    /// Call with `lock` held.
    private static func save() {
        guard let folder else { return }
        let url = folder.appendingPathComponent("\(getpid()).json")
        if live.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let file = File(ownerPath: executablePath(of: getpid()) ?? "", children: live.values.map(\.entry))
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
