import Foundation

// Foundation only, so `CanvasGraph` can group files without linking CodeGraphKit or BicycleCore.

public enum RepoBuildTargets {
    /// Only folders that hold a listed source file count.
    public static func detect(root: URL, paths: [String]) -> [String] {
        var folders: Set<String> = [""]
        for path in paths {
            var folder = parent(path)
            while !folder.isEmpty, folders.insert(folder).inserted { folder = parent(folder) }
        }
        let fm = FileManager.default
        func exists(_ folder: String, _ name: String) -> Bool {
            fm.fileExists(atPath: root.appendingPathComponent(folder.isEmpty ? name : folder + "/" + name).path)
        }
        func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : folder + "/" + name }
        var targets: Set<String> = []
        let realRoot = Py.realpath(root.path)
        for folder in folders.sorted() {
            if exists(folder, "Package.swift") {
                var visited: Set<String> = []
                let named = swiftPackageTargets(folder, root: root, realRoot: realRoot, visited: &visited)
                    .filter(folders.contains)
                if named.isEmpty { targets.insert(folder) } else { targets.formUnion(named) }
            }
            if exists(folder, "package.json") || exists(folder, "go.mod") || exists(folder, "Cargo.toml") {
                targets.insert(folder)
            }
            if exists(folder, "pyproject.toml") || exists(folder, "setup.py") || exists(folder, "setup.cfg") {
                var packages: [String] = []
                for base in [folder, join(folder, "src")] where folders.contains(base) {
                    for child in folders where parent(child) == base && !child.isEmpty
                        && exists(child, "__init__.py") {
                        packages.append(child)
                    }
                }
                if packages.isEmpty { targets.insert(folder) } else { targets.formUnion(packages) }
            }
        }
        return targets.sorted()
    }

    /// Symlinks are resolved; folders that resolve outside the repository are dropped.
    static func swiftPackageTargets(_ folder: String, root: URL, realRoot: String,
                                    visited: inout Set<String>) -> [String] {
        guard visited.insert(folder).inserted else { return [] }
        let manifest = root.appendingPathComponent(folder.isEmpty ? "Package.swift" : folder + "/Package.swift")
        guard let text = try? String(contentsOf: manifest, encoding: .utf8) else { return [] }
        func repoRelative(_ relative: String) -> String? {
            let joined = folder.isEmpty ? relative : folder + "/" + relative
            let real = Py.realpath(Py.join(realRoot, joined))
            if real == realRoot { return "" }
            guard real.hasPrefix(realRoot + "/") else { return nil }
            return String(real.dropFirst(realRoot.count + 1))
        }
        var result = swiftTargetFolders(text).compactMap(repoRelative)
        for dependency in localPackagePaths(text) {
            guard let local = repoRelative(dependency) else { continue }
            result += swiftPackageTargets(local, root: root, realRoot: realRoot, visited: &visited)
        }
        return result
    }

    public static func localPackagePaths(_ text: String) -> [String] {
        guard let regex = try? NSRegularExpression(
            pattern: #"\.package\(\s*(?:name:\s*"[^"]*"\s*,\s*)?path:\s*"([^"]+)""#) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            var path = ns.substring(with: $0.range(at: 1))
            while path.hasSuffix("/") { path.removeLast() }
            if path.hasPrefix("./") { path.removeFirst(2) }
            return path
        }
    }

    /// `targets` must be sorted longest first.
    public static func target(of path: String, longestFirst targets: [String]) -> String {
        for target in targets where target.isEmpty || path.hasPrefix(target + "/") { return target }
        return path.firstIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    /// A `.target(name:)` dependency names a real target too, so a stray match only adds a real folder.
    public static func swiftTargetFolders(_ text: String) -> [String] {
        let kinds = "target|executableTarget|testTarget|macro|plugin|systemLibrary"
        guard let nameRegex = try? NSRegularExpression(pattern: #"\.(?:\#(kinds))\s*\(\s*name:\s*"([^"]+)""#),
              let pathRegex = try? NSRegularExpression(pattern: #"path:\s*"([^"]+)""#) else { return [] }
        let ns = text as NSString
        let matches = nameRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        var folders: Set<String> = []
        for (index, match) in matches.enumerated() {
            let name = ns.substring(with: match.range(at: 1))
            for base in ["Sources", "Tests", "Plugins"] { folders.insert(base + "/" + name) }
            let start = match.range.location + match.range.length
            let end = index + 1 < matches.count ? matches[index + 1].range.location : ns.length
            let window = NSRange(location: start, length: max(0, end - start))
            if let path = pathRegex.firstMatch(in: text, range: window) {
                var folder = ns.substring(with: path.range(at: 1))
                while folder.hasSuffix("/") { folder.removeLast() }
                if folder.hasPrefix("./") { folder.removeFirst(2) }
                if !folder.isEmpty { folders.insert(folder) }
            }
        }
        return folders.sorted()
    }

    public static func parent(_ path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }
}
