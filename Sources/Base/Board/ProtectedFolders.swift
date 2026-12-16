import Foundation

/// Home folders macOS guards with a privacy prompt. A walk never enters one unless the board's folder is inside it.
public enum ProtectedFolders {

    public struct Folder: Sendable, Equatable {
        /// "Downloads", "iCloud Drive".
        public let name: String
        public let path: String
    }

    /// iCloud Drive before Library, so the most specific folder is found first.
    public static func all(home: String = NSHomeDirectory()) -> [Folder] {
        let base = trimmed(home)
        return [
            Folder(name: "iCloud Drive", path: base + "/Library/Mobile Documents"),
            Folder(name: "Desktop", path: base + "/Desktop"),
            Folder(name: "Documents", path: base + "/Documents"),
            Folder(name: "Downloads", path: base + "/Downloads"),
            Folder(name: "Music", path: base + "/Music"),
            Folder(name: "Pictures", path: base + "/Pictures"),
            Folder(name: "Movies", path: base + "/Movies"),
            Folder(name: "Library", path: base + "/Library"),
        ]
    }

    public static func folder(containing path: String, home: String = NSHomeDirectory()) -> Folder? {
        let target = trimmed(path)
        return all(home: home).first { isInside(target, $0.path) }
    }

    /// `path` is in a guarded folder that `root` is not in.
    public static func shouldSkip(_ path: String, root: String, home: String = NSHomeDirectory()) -> Bool {
        guard let folder = folder(containing: path, home: home) else { return false }
        return !isInside(trimmed(root), folder.path)
    }

    /// Those inside `root` and not containing it.
    public static func reachable(from root: String, home: String = NSHomeDirectory()) -> [Folder] {
        let base = trimmed(root)
        return all(home: home).filter { isInside($0.path, base) && !isInside(base, $0.path) }
    }

    /// Home itself, or the top of Desktop, Documents, Downloads, Music or Pictures; `nil` otherwise.
    public static func broadFolderName(_ path: String, home: String = NSHomeDirectory()) -> String? {
        if path.trimmingCharacters(in: .whitespaces).isEmpty { return nil }
        let target = trimmed(path)
        if target.isEmpty || target == "/Users" { return "the top of the disk" }
        if target == trimmed(home) { return "your home folder" }
        let roots = ["Desktop", "Documents", "Downloads", "Music", "Pictures"]
        for name in roots where target == trimmed(home) + "/" + name {
            return "your \(name) folder"
        }
        return nil
    }

    public static func isInside(_ path: String, _ folder: String) -> Bool {
        let p = trimmed(path), f = trimmed(folder)
        if f.isEmpty { return true }
        return p == f || p.hasPrefix(f + "/")
    }

    private static func trimmed(_ path: String) -> String {
        var p = (path as NSString).expandingTildeInPath
        while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p == "/" ? "" : p
    }
}
