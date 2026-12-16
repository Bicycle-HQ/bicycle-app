import Foundation

/// Node is not bundled; the person's own Node is found once at setup and recorded.
public struct SlidesNode: Sendable, Equatable {
    public let node: URL
    public let npm: URL
    public let version: String

    /// First on PATH so `#!/usr/bin/env node` finds this node.
    public var directory: URL { node.deletingLastPathComponent() }

    /// `engines.node` of @open-slide/core 2.3.2, Vite 8.3.8, rolldown and plugin-react.
    public static let requirement = "^20.19.0 || >=22.12.0"

    public enum Lookup: Sendable, Equatable {
        case found(SlidesNode)
        case tooOld(path: String, version: String)
        case missing
    }

    public static func satisfies(_ version: String) -> Bool {
        let parts = version.trimmingCharacters(in: .whitespacesAndNewlines)
            .drop { $0 == "v" }.split(separator: ".").prefix(2).map { Int($0) ?? -1 }
        guard parts.count == 2, parts[0] >= 0 else { return false }
        let (major, minor) = (parts[0], parts[1])
        if major == 20 { return minor >= 19 }
        if major == 22 { return minor >= 12 }
        return major > 22
    }

    /// `CANVAS_SLIDES_NODE_DIRS` (colon-separated, may be empty) replaces the whole list.
    static func candidateDirectories() -> [String] {
        if let override = ProcessInfo.processInfo.environment["CANVAS_SLIDES_NODE_DIRS"] {
            return override.split(separator: ":").map(String.init)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        func versions(_ folder: String, bin: String) -> [String] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            return names.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
                .map { folder + "/" + $0 + bin }
        }
        var seen = Set<String>()
        return (LoginShellPath.directories
            + versions(home + "/.nvm/versions/node", bin: "/bin")
            + [home + "/.volta/bin"]
            + versions(home + "/.local/share/fnm/node-versions", bin: "/installation/bin")
            + versions(home + "/Library/Application Support/fnm/node-versions", bin: "/installation/bin"))
            .filter { seen.insert($0).inserted }
    }

    /// Blocking (runs `node --version`): call off the main actor.
    public static func find() -> Lookup {
        var oldest: (path: String, version: String)?
        for folder in candidateDirectories() {
            let node = URL(fileURLWithPath: folder).appendingPathComponent("node")
            let npm = URL(fileURLWithPath: folder).appendingPathComponent("npm")
            guard FileManager.default.isExecutableFile(atPath: node.path),
                  FileManager.default.isExecutableFile(atPath: npm.path),
                  let version = version(of: node) else { continue }
            if satisfies(version) { return .found(SlidesNode(node: node, npm: npm, version: version)) }
            if oldest == nil { oldest = (node.path, version) }
        }
        return oldest.map { .tooOld(path: $0.path, version: $0.version) } ?? .missing
    }

    static func version(of node: URL) -> String? {
        guard let output = try? ProcessRunner.run(binary: node.path, args: ["--version"], idleTimeout: 10,
                                                  readerGrace: 2, label: "slides-node-version"),
              output.status == 0 else { return nil }
        let text = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasPrefix("v") ? text : nil
    }

    // MARK: - Recorded

    public static let recordFile = ".bicycle-node"

    /// Not run, so a deck starts without waiting for a version check.
    public static func recorded(in workspace: URL) -> SlidesNode? {
        guard let text = try? String(contentsOf: workspace.appendingPathComponent(recordFile), encoding: .utf8)
        else { return nil }
        let lines = text.split(separator: "\n").map(String.init)
        guard let path = lines.first, !path.isEmpty else { return nil }
        let node = URL(fileURLWithPath: path)
        let npm = node.deletingLastPathComponent().appendingPathComponent("npm")
        guard FileManager.default.isExecutableFile(atPath: node.path),
              FileManager.default.isExecutableFile(atPath: npm.path) else { return nil }
        return SlidesNode(node: node, npm: npm, version: lines.dropFirst().first ?? "")
    }

    public func record(in workspace: URL) throws {
        try (node.path + "\n" + version + "\n").write(
            to: workspace.appendingPathComponent(Self.recordFile), atomically: true, encoding: .utf8)
    }

    public func path(after base: String?) -> String {
        let rest = (base ?? "/usr/bin:/bin:/usr/sbin:/sbin").split(separator: ":").map(String.init)
            .filter { $0 != directory.path }
        return ([directory.path] + rest).joined(separator: ":")
    }

    /// No shell, so no login profile can put another node first.
    public func npmLaunch(_ arguments: [String]) -> ServeLaunch {
        .argv(executable: URL(fileURLWithPath: "/usr/bin/env"),
              arguments: ["PATH=" + path(after: ProcessInfo.processInfo.environment["PATH"]), npm.path] + arguments)
    }
}
