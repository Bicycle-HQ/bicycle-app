import Foundation
import Synchronization

/// Traces macOS protected-folder prompts back to their cause. Product events carry the folder kind only, once per launch.
public enum SpawnLog {
    /// Plus home and `/`, from which a child can walk into them.
    public static let promptingKinds: Set<String> = [
        "documents", "desktop", "downloads", "music", "pictures", "movies",
        "icloud", "removable", "home", "root",
    ]

    public static func folderKind(_ path: String, home: String = NSHomeDirectory()) -> String {
        let p = (path as NSString).standardizingPath
        if p == "/" { return "root" }
        if p.hasPrefix("/Volumes/") { return "removable" }
        guard p == home || p.hasPrefix(home + "/") else {
            return p.hasPrefix("/System") || p.hasPrefix("/usr") || p.hasPrefix("/Applications")
                || p.hasPrefix("/opt") || p.hasPrefix("/private") || p.hasPrefix("/Library") ? "system" : "other"
        }
        if p == home { return "home" }
        let first = String(p.dropFirst(home.count + 1).split(separator: "/").first ?? "")
        switch first {
        case "Documents": return "documents"
        case "Desktop": return "desktop"
        case "Downloads": return "downloads"
        case "Music": return "music"
        case "Pictures": return "pictures"
        case "Movies": return "movies"
        case ".canvas-mac": return "bicycle"
        case "Library":
            return p.hasPrefix(home + "/Library/Mobile Documents") ? "icloud" : "library"
        default: return first.hasPrefix(".") ? "hidden" : "other"
        }
    }

    /// `directory` nil inherits Bicycle's. Only the first two args, cut to 60 chars, so prompts and keys never reach the log.
    public static func note(label: String, binary: String, args: [String], directory: String?) {
        #if os(WASI)
        let cwd = directory ?? "/"  // the browser starts no processes
        #else
        let cwd = directory ?? FileManager.default.currentDirectoryPath
        #endif
        let shown = args.prefix(2).map { $0.count > 60 ? String($0.prefix(60)) + "…" : $0 }
        let more = args.count > 2 ? " +\(args.count - 2) more" : ""
        let kind = folderKind(cwd)
        Trace.line("spawn label=\(label) binary=\(binary) args=\(shown)\(more) cwd=\(cwd)"
                   + (directory == nil ? " (inherited)" : "") + " kind=\(kind) "
                   + "ms_since_process_start=\(LaunchClock.millisecondsSinceStart)")
        report(requester: label, program: (binary as NSString).lastPathComponent, kind: kind, how: "spawn")
    }

    /// Logged only for prompting kinds, once per requester and path per launch.
    public static func folderCheck(requester: String, path: String) {
        let kind = folderKind(path)
        guard promptingKinds.contains(kind) else { return }
        let first = seenPaths.withLock { $0.insert(requester + "\u{0}" + path).inserted }
        guard first else { return }
        Trace.line("folder-check requester=\(requester) path=\(path) kind=\(kind) "
                   + "ms_since_process_start=\(LaunchClock.millisecondsSinceStart)")
        report(requester: requester, program: "Bicycle", kind: kind, how: "read")
    }

    private static let seenPaths = Mutex(Set<String>())
    private static let reported = Mutex(Set<String>())

    private static func report(requester: String, program: String, kind: String, how: String) {
        guard promptingKinds.contains(kind) else { return }
        let first = reported.withLock { $0.insert("\(requester)|\(program)|\(kind)").inserted }
        guard first else { return }
        ProductEvents.capture("protected_folder_access", [
            "requester": .string(requester),
            "program": .string(program),
            "folder_kind": .string(kind),
            "access": .string(how),
            "ms_since_process_start": .int(LaunchClock.millisecondsSinceStart),
        ])
    }
}
