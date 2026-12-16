import Foundation

/// A separate worktree a web mockup's run changes, so the person's own files stay as they are. Git runs with gc and maintenance off.
struct MockupWorktree: Sendable {
    struct Failure: Error, Sendable {
        let text: String
    }

    let tree: String
    /// The same subfolder the board's folder is of its repository.
    let folder: String
    let out: String
    let repository: String
    let uncommitted: Bool

    struct Result: Sendable {
        var now: Data?
        var withChange: Data?
        var changed: [String]
        var nonFrontend: [String]
        var diffPath: String?
        var removed: Bool
    }

    static func make(folder: String) -> Swift.Result<MockupWorktree, Failure> {
        guard let top = git(["rev-parse", "--show-toplevel"], in: folder)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !top.isEmpty else {
            return .failure(Failure(text: "the project is not in a git repository"))
        }
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bicycle-mockups")
            .appendingPathComponent(String(UUID().uuidString.lowercased().prefix(8)))
        let tree = base.appendingPathComponent("tree").path
        let out = base.appendingPathComponent("shots").path
        do {
            try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        } catch {
            return .failure(Failure(text: "no folder for the screenshots (\(error.localizedDescription))"))
        }
        guard git(["worktree", "add", "--detach", tree, "HEAD"], in: top) != nil else {
            return .failure(Failure(text: "git could not add a worktree"))
        }
        var applied = false
        if let diff = git(["diff", "HEAD", "--binary"], in: top), !diff.isEmpty {
            let patch = base.appendingPathComponent("uncommitted.diff")
            if (try? diff.write(to: patch, atomically: true, encoding: .utf8)) != nil {
                applied = git(["apply", "--whitespace=nowarn", patch.path], in: tree) != nil
            }
        }
        let resolvedTop = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
        let resolvedFolder = URL(fileURLWithPath: folder).resolvingSymlinksInPath().path
        let relative = resolvedFolder.hasPrefix(resolvedTop + "/") ? String(resolvedFolder.dropFirst(resolvedTop.count + 1)) : ""
        let inner = relative.isEmpty ? tree : URL(fileURLWithPath: tree).appendingPathComponent(relative).path
        return .success(MockupWorktree(tree: tree, folder: inner, out: out, repository: top, uncommitted: applied))
    }

    func finish() -> Result {
        let files = FileManager.default
        let now = files.contents(atPath: out + "/now.png")
        let withChange = files.contents(atPath: out + "/with-change.png")
        // A linked `node_modules` is the person's: remove the link, never its target.
        for folder in Set([tree, self.folder]) {
            let link = folder + "/node_modules"
            if (try? files.destinationOfSymbolicLink(atPath: link)) != nil { try? files.removeItem(atPath: link) }
        }
        let status = Self.git(["status", "--porcelain", "--untracked-files=all"], in: tree) ?? ""
        let changed = status.split(separator: "\n").compactMap { line -> String? in
            guard line.count > 3 else { return nil }
            var path = String(line.dropFirst(3))
            if let arrow = path.range(of: " -> ") { path = String(path[arrow.upperBound...]) }
            path = path.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            return path.hasPrefix("node_modules") ? nil : path
        }
        var diffPath: String?
        if let diff = Self.git(["diff"], in: tree), !diff.isEmpty {
            let path = URL(fileURLWithPath: out).deletingLastPathComponent().appendingPathComponent("change.diff").path
            if (try? diff.write(toFile: path, atomically: true, encoding: .utf8)) != nil { diffPath = path }
        }
        let removed = Self.git(["worktree", "remove", "--force", tree], in: repository) != nil
        // The run's other files can be 80 MB: only screenshots and diff stay.
        let work = URL(fileURLWithPath: out).deletingLastPathComponent()
        let keep: Set<String> = [URL(fileURLWithPath: out).lastPathComponent, "change.diff"]
        for name in (try? files.contentsOfDirectory(atPath: work.path)) ?? [] where !keep.contains(name) {
            try? files.removeItem(at: work.appendingPathComponent(name))
        }
        return Result(now: now, withChange: withChange, changed: changed,
                      nonFrontend: changed.filter { !Self.isFrontend($0) }, diffPath: diffPath, removed: removed)
    }

    func remove() {
        _ = Self.git(["worktree", "remove", "--force", tree], in: repository)
    }

    static func isFrontend(_ path: String) -> Bool {
        let lower = path.lowercased()
        let name = (lower as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        let frontendExtensions: Set<String> = ["html", "htm", "css", "scss", "sass", "less", "js", "jsx", "ts", "tsx",
                                               "mjs", "vue", "svelte", "astro", "svg", "png", "jpg", "jpeg", "gif",
                                               "webp", "ico", "woff", "woff2"]
        guard frontendExtensions.contains(ext) else { return false }
        if name.contains(".config.") || name.hasPrefix("vite.config") || name.hasPrefix("next.config") { return false }
        let backendParts = ["server/", "api/", "backend/", "db/", "database/", "migrations/", "prisma/", "functions/"]
        return !backendParts.contains { lower.hasPrefix($0) || lower.contains("/" + $0) }
    }

    @discardableResult
    static func git(_ arguments: [String], in folder: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder, "-c", "gc.auto=0", "-c", "maintenance.auto=false"] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
