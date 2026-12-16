import CryptoKit
import Foundation
import Base

/// `~/.claude/skills` covers Claude Code; `~/.agents/skills` covers Codex and Pi. OpenCode reads both and dedupes by name.
/// A target folder with `.bicycle-managed` is replaced when its hash differs; one without the marker is the user's and left alone.
/// Copies, not links: a link into the bundle breaks when the app moves. A folder is written only when an agent that reads it is present.
enum BundledSkillInstaller {
    static let markerName = ".bicycle-managed"

    static let configFolders: [(HarnessID, String)] = [
        (.claude, ".claude"), (.codex, ".codex"), (.opencode, ".config/opencode"), (.pi, ".pi/agent"),
    ]

    /// `binaries` may run the login shell once (up to 10 s): call off the main thread only.
    static func presentAgents(home: URL, binaries: Bool) -> Set<HarnessID> {
        var present: Set<HarnessID> = []
        for (id, folder) in configFolders {
            var isDirectory: ObjCBool = false
            let path = home.appendingPathComponent(folder, isDirectory: true).path
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                present.insert(id)
            } else if binaries, AgentProbe.executable(id) != nil {
                present.insert(id)
            }
        }
        return present
    }

    static func targetRoots(for agents: Set<HarnessID>) -> [String] {
        var roots: [String] = []
        for agent in [HarnessID.claude, .codex, .pi, .opencode] where agents.contains(agent) {
            if let folder = agent.userSkillsFolder, !roots.contains(folder) { roots.append(folder) }
        }
        return roots
    }

    enum Outcome: Equatable {
        case installed, replaced, unchanged, userOwned
        case failed(String)
    }

    /// Runs off the main thread and never throws.
    static func installAtLaunch() {
        DispatchQueue.global(qos: .utility).async {
            guard let skills = Bundle.main.resourceURL?.appendingPathComponent("Skills", isDirectory: true) else {
                return
            }
            let home = FileManager.default.homeDirectoryForCurrentUser
            install(from: skills, home: home,
                    roots: targetRoots(for: presentAgents(home: home, binaries: true)),
                    version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                        ?? "unknown")
        }
    }

    /// `home` is a parameter so a check can point it at a scratch folder.
    @discardableResult
    static func install(from source: URL, home: URL, roots: [String], version: String) -> [String: Outcome] {
        guard !roots.isEmpty else {
            Trace.line("skills: no coding agent found (Claude Code, Codex, OpenCode or Pi), nothing installed")
            return [:]
        }
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: source.path) else {
            Trace.line("skills: no bundled skills at \(source.path)")
            return [:]
        }
        var outcomes: [String: Outcome] = [:]
        for name in names.sorted() {
            let skill = source.appendingPathComponent(name, isDirectory: true)
            guard files.fileExists(atPath: skill.appendingPathComponent("SKILL.md").path) else { continue }
            guard let hash = contentHash(of: skill) else {
                Trace.line("skills: could not hash bundled \(name)")
                continue
            }
            let marker = "version \(version)\nsha256 \(hash)\n"
            for root in roots {
                let target = home.appendingPathComponent(root, isDirectory: true)
                    .appendingPathComponent(name, isDirectory: true)
                let outcome = installOne(skill: skill, into: target, hash: hash, marker: marker)
                outcomes["\(root)/\(name)"] = outcome
                switch outcome {
                case .installed: Trace.line("skills: installed \(name) in ~/\(root)")
                case .replaced: Trace.line("skills: updated \(name) in ~/\(root)")
                case .unchanged: Trace.line("skills: \(name) in ~/\(root) is current")
                case .userOwned: Trace.line("skills: ~/\(root)/\(name) has no \(markerName), left as the user's own copy")
                case .failed(let why): Trace.line("skills: could not install \(name) in ~/\(root) — \(why)")
                }
            }
        }
        return outcomes
    }

    private static func installOne(skill: URL, into target: URL, hash: String, marker: String) -> Outcome {
        let files = FileManager.default
        let exists = files.fileExists(atPath: target.path)
        if exists {
            let markerURL = target.appendingPathComponent(markerName)
            guard files.fileExists(atPath: markerURL.path) else { return .userOwned }
            let written = (try? String(contentsOf: markerURL, encoding: .utf8)) ?? ""
            if written.split(separator: "\n").contains(where: { $0 == "sha256 \(hash)" }) { return .unchanged }
        }
        let parent = target.deletingLastPathComponent()
        let temp = parent.appendingPathComponent(".\(target.lastPathComponent).bicycle-\(UUID().uuidString)",
                                                 isDirectory: true)
        do {
            try files.createDirectory(at: parent, withIntermediateDirectories: true)
            try files.copyItem(at: skill, to: temp)
            try Data(marker.utf8).write(to: temp.appendingPathComponent(markerName))
            if exists {
                _ = try files.replaceItemAt(target, withItemAt: temp)
                return .replaced
            }
            try files.moveItem(at: temp, to: target)
            return .installed
        } catch {
            try? files.removeItem(at: temp)
            return .failed(error.localizedDescription)
        }
    }

    /// Over every file's relative path and contents, in path order; skips the marker and `.DS_Store`.
    static func contentHash(of folder: URL) -> String? {
        let base = folder.standardizedFileURL.resolvingSymlinksInPath().path
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: []
        ) else { return nil }
        var entries: [(String, URL)] = []
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            if name == markerName || name == ".DS_Store" { continue }
            let full = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard full.hasPrefix(base + "/") else { return nil }
            entries.append((String(full.dropFirst(base.count + 1)), url))
        }
        var hasher = SHA256()
        for (path, url) in entries.sorted(by: { $0.0 < $1.0 }) {
            guard let data = try? Data(contentsOf: url) else { return nil }
            hasher.update(data: Data(path.utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: Data(String(data.count).utf8))
            hasher.update(data: Data([0]))
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

#if DEBUG
extension BundledSkillInstaller {
    /// `CanvasMac install-skills --source <dir> --home <dir> [--binaries]`, for a hand check. Debug builds only.
    static func runCheck(arguments: [String]) -> Int32 {
        func value(_ flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let source = value("--source"), let home = value("--home") else {
            FileHandle.standardError.write(Data("usage: install-skills --source <dir> --home <dir>\n".utf8))
            return 2
        }
        let homeURL = URL(fileURLWithPath: home, isDirectory: true)
        let agents = presentAgents(home: homeURL, binaries: arguments.contains("--binaries"))
        print("agents: \(agents.map(\.rawValue).sorted().joined(separator: ", "))")
        let outcomes = install(from: URL(fileURLWithPath: source, isDirectory: true),
                               home: homeURL, roots: targetRoots(for: agents),
                               version: value("--version") ?? "dev")
        for key in outcomes.keys.sorted() { print("\(key): \(outcomes[key]!)") }
        return 0
    }
}
#endif
