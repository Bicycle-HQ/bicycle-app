import Base
import Foundation

/// Idle timeout for every tool a provider runs.
let graphToolTimeout: TimeInterval = 10

let graphSkippedFolders: Set<String> = [".git", ".build", "node_modules", "dist", "build", "target", "vendor",
                                        "third_party", ".entire", "DerivedData", "Pods", ".venv", "__pycache__"]

/// Needs entire-graph installed and `.entire` in the repo.
public struct EntireGraphProvider: DependencyGraphProviding {
    public init() {}
    public var tier: DependencyGraphSummary.Tier { .entire }

    public func summary(root: String, run: any CommandRunning, cap: Int) -> DependencyGraphSummary? {
        guard FileManager.default.fileExists(atPath: root + "/.entire") else {
            Trace.line("code graph: skipped root=\(root) reason=no .entire")
            return nil
        }
        let started = Date()
        func ms() -> Int { Int(Date().timeIntervalSince(started) * 1000) }
        Trace.line("code graph: index start root=\(root)")
        guard run.run("entire", ["graph", "index", "--repo", root], in: root, idleTimeout: graphToolTimeout,
                      cap: 2_000) != nil else {
            Trace.line("code graph: index failed root=\(root) ms=\(ms())")
            return nil
        }
        Trace.line("code graph: index complete root=\(root) ms=\(ms())")
        guard let found = run.run("entire", ["graph", "search", "--repo", root, "--head", "--profile", "full",
                                             "--query", "modules and their dependencies, entry points"],
                                  in: root, idleTimeout: graphToolTimeout, cap: cap),
              !found.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Trace.line("code graph: search empty or failed root=\(root) ms=\(ms())")
            return nil
        }
        Trace.line("code graph: search done root=\(root) chars=\(found.count) ms=\(ms())")
        return DependencyGraphSummary(tier: .entire, notes: "Code graph search (entire):\n" + found)
    }
}

/// Reads manifests without building: `Package.swift`, `package.json` workspaces, `Cargo.toml`, `go.mod`.
public struct ManifestGraphProvider: DependencyGraphProviding {
    public init() {}
    public var tier: DependencyGraphSummary.Tier { .manifest }

    public func summary(root: String, run: any CommandRunning, cap: Int) -> DependencyGraphSummary? {
        let fm = FileManager.default
        if fm.fileExists(atPath: root + "/Package.swift"), let found = swiftPackage(root: root, run: run) { return found }
        if let found = npmWorkspaces(root: root) { return found }
        if let found = cargoWorkspace(root: root) { return found }
        if let gomod = try? String(contentsOfFile: root + "/go.mod", encoding: .utf8),
           let line = gomod.split(separator: "\n").first(where: { $0.hasPrefix("module ") }) {
            let name = String(line.dropFirst("module ".count)).trimmingCharacters(in: .whitespaces)
            return DependencyGraphSummary(tier: .manifest, modules: [.init(name: name, path: ".")])
        }
        return nil
    }

    func swiftPackage(root: String, run: any CommandRunning) -> DependencyGraphSummary? {
        guard let dump = run.run("swift", ["package", "dump-package"], in: root, idleTimeout: 20, cap: 2_000_000),
              let data = dump.data(using: .utf8),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let targets = json["targets"] as? [[String: Any]] else { return nil }
        var modules: [DependencyGraphSummary.Module] = []
        var edges: [DependencyGraphSummary.Edge] = []
        var entries: [String] = []
        for target in targets {
            guard let name = target["name"] as? String else { continue }
            let type = target["type"] as? String ?? "regular"
            if type == "test" { continue }
            modules.append(.init(name: name, path: (target["path"] as? String) ?? name))
            if type == "executable" { entries.append(name) }
            for dependency in (target["dependencies"] as? [[String: Any]]) ?? [] {
                let named = (dependency["byName"] ?? dependency["target"]) as? [Any]
                if let to = named?.first as? String { edges.append(.init(from: name, to: to, kind: .dependency)) }
            }
        }
        guard !modules.isEmpty else { return nil }
        let names = Set(modules.map(\.name))
        edges = Array(edges.filter { names.contains($0.to) }.prefix(DependencyGraphSummary.edgeLimit))
        return DependencyGraphSummary(tier: .manifest, modules: modules, edges: edges, entryPoints: entries)
    }

    func npmWorkspaces(root: String) -> DependencyGraphSummary? {
        guard let json = Self.json(root + "/package.json") else { return nil }
        let patterns = (json["workspaces"] as? [String]) ?? ((json["workspaces"] as? [String: Any])?["packages"] as? [String]) ?? []
        guard !patterns.isEmpty else { return nil }
        var packages: [(name: String, path: String, deps: [String])] = []
        for path in Self.expand(patterns, root: root) {
            guard let pkg = Self.json(root + "/" + path + "/package.json"), let name = pkg["name"] as? String else { continue }
            let deps = ["dependencies", "devDependencies", "peerDependencies"]
                .flatMap { ((pkg[$0] as? [String: Any]) ?? [:]).keys }
            packages.append((name, path, deps.sorted()))
        }
        guard !packages.isEmpty else { return nil }
        let names = Set(packages.map(\.name))
        let edges = packages.flatMap { p in p.deps.filter(names.contains).map { DependencyGraphSummary.Edge(from: p.name, to: $0, kind: .dependency) } }
        return DependencyGraphSummary(tier: .manifest, modules: packages.map { .init(name: $0.name, path: $0.path) },
                                      edges: Array(edges.prefix(DependencyGraphSummary.edgeLimit)))
    }

    func cargoWorkspace(root: String) -> DependencyGraphSummary? {
        guard let toml = try? String(contentsOfFile: root + "/Cargo.toml", encoding: .utf8),
              toml.contains("[workspace]"),
              let start = toml.range(of: "members"), let open = toml[start.upperBound...].firstIndex(of: "["),
              let close = toml[open...].firstIndex(of: "]") else { return nil }
        let patterns = toml[toml.index(after: open)..<close].split(separator: ",")
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " \n\t\"'")) }.filter { !$0.isEmpty }
        let paths = Self.expand(patterns, root: root)
        guard !paths.isEmpty else { return nil }
        let names = Dictionary(uniqueKeysWithValues: paths.map { ($0, URL(fileURLWithPath: $0).lastPathComponent) })
        var edges: [DependencyGraphSummary.Edge] = []
        for path in paths {
            guard let member = try? String(contentsOfFile: root + "/" + path + "/Cargo.toml", encoding: .utf8) else { continue }
            for other in paths where other != path {
                let rel = URL(fileURLWithPath: other).lastPathComponent
                if member.contains("path = \"../\(rel)\"") || member.contains("path=\"../\(rel)\"") {
                    edges.append(.init(from: names[path]!, to: names[other]!, kind: .dependency))
                }
            }
        }
        return DependencyGraphSummary(tier: .manifest, modules: paths.map { .init(name: names[$0]!, path: $0) },
                                      edges: Array(edges.prefix(DependencyGraphSummary.edgeLimit)))
    }

    static func json(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func expand(_ patterns: [String], root: String) -> [String] {
        var out: [String] = []
        for pattern in patterns {
            if pattern.hasSuffix("/*") || pattern.hasSuffix("/**") {
                let base = String(pattern.split(separator: "/", omittingEmptySubsequences: true).dropLast().joined(separator: "/"))
                let children = (try? FileManager.default.contentsOfDirectory(atPath: root + "/" + base)) ?? []
                out += children.sorted().filter { !$0.hasPrefix(".") }.map { base + "/" + $0 }
                    .filter { var dir: ObjCBool = false; return FileManager.default.fileExists(atPath: root + "/" + $0, isDirectory: &dir) && dir.boolValue }
            } else if FileManager.default.fileExists(atPath: root + "/" + pattern) {
                out.append(pattern)
            }
        }
        return out
    }
}

/// Relative imports resolve against the importing file; named imports match a folder of that name.
public struct ImportScanGraphProvider: DependencyGraphProviding {
    public init() {}
    public var tier: DependencyGraphSummary.Tier { .imports }

    static let pattern = #"^import (\w+)|from ['"](\.{1,2}/[^'"]+|@[\w-]+/[\w-]+)['"]|^from ([\w.]+) import|^use (crate|super)::(\w+)"#

    public func summary(root: String, run: any CommandRunning, cap: Int) -> DependencyGraphSummary? {
        var args = ["--no-heading", "-o", "-N", "--max-count", "50", "-e", Self.pattern]
        for skip in graphSkippedFolders { args += ["-g", "!\(skip)/"] }
        let roots = Self.searchRoots(root)
        guard !roots.isEmpty else { return nil }
        args += roots
        guard let output = run.run("rg", args, in: root, idleTimeout: graphToolTimeout, cap: 400_000),
              !output.isEmpty else { return nil }
        var counts: [DependencyGraphSummary.Edge: Int] = [:]
        for line in output.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            var file = String(line[..<colon])
            if file.hasPrefix("./") { file.removeFirst(2) }
            let match = String(line[line.index(after: colon)...])
            let from = Self.fold(file, dropLast: true)
            guard let to = Self.target(of: match, file: file), !from.isEmpty, from != to else { continue }
            counts[.init(from: from, to: to, kind: .imports), default: 0] += 1
        }
        guard !counts.isEmpty else { return nil }
        let edges = counts.sorted { $0.value != $1.value ? $0.value > $1.value : "\($0.key.from)\($0.key.to)" < "\($1.key.from)\($1.key.to)" }
            .prefix(DependencyGraphSummary.edgeLimit).map(\.key)
        let modules = Array(Set(edges.flatMap { [$0.from, $0.to] })).sorted().map { DependencyGraphSummary.Module(name: $0, path: $0) }
        return DependencyGraphSummary(tier: .imports, modules: modules, edges: edges)
    }

    /// Lists top-level entries around guarded folders so macOS never asks for Desktop or Downloads in Bicycle's name.
    static func searchRoots(_ root: String) -> [String] {
        let guarded = Set(ProtectedFolders.reachable(from: root).map(\.path))
        guard !guarded.isEmpty else { return ["."] }
        let base = URL(fileURLWithPath: root).standardizedFileURL.path
        let names = (try? FileManager.default.contentsOfDirectory(atPath: base)) ?? []
        let kept = names.sorted().filter { name in
            !name.hasPrefix(".") && !graphSkippedFolders.contains(name)
                && !guarded.contains(where: { ProtectedFolders.isInside($0, base + "/" + name) })
        }
        return kept
    }

    static func fold(_ path: String, dropLast: Bool) -> String {
        var parts = path.split(separator: "/").map(String.init)
        if dropLast { parts = Array(parts.dropLast()) }
        return parts.prefix(2).joined(separator: "/")
    }

    static func target(of match: String, file: String) -> String? {
        guard let quote = match.firstIndex(where: { $0 == "'" || $0 == "\"" }) else { return nil }
        let rest = match[match.index(after: quote)...]
        let spec = String(rest.prefix { $0 != "'" && $0 != "\"" })
        guard spec.hasPrefix(".") else { return nil }
        var parts = file.split(separator: "/").map(String.init).dropLast()
        for piece in spec.split(separator: "/") {
            if piece == "." { continue }
            if piece == ".." { if !parts.isEmpty { parts = parts.dropLast() } } else { parts.append(String(piece)) }
        }
        let folded = Array(parts).dropLast().prefix(2).joined(separator: "/")
        return folded.isEmpty ? nil : folded
    }
}

/// The floor: never fails.
public struct TreeGraphProvider: DependencyGraphProviding {
    public init() {}
    public var tier: DependencyGraphSummary.Tier { .tree }

    static let lineCountedFiles = 2_000

    public func summary(root: String, run: any CommandRunning, cap: Int) -> DependencyGraphSummary? {
        let fm = FileManager.default
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath()
        let prefix = base.path + "/"
        var modules: [String: DependencyGraphSummary.Module] = [:]
        var counted = 0
        let enumerator = fm.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                       options: [.skipsHiddenFiles])
        while let url = enumerator?.nextObject() as? URL {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory, graphSkippedFolders.contains(url.lastPathComponent)
                || ProtectedFolders.shouldSkip(url.path, root: base.path) {
                enumerator?.skipDescendants(); continue
            }
            if isDirectory { continue }
            let full = url.resolvingSymlinksInPath().path
            guard full.hasPrefix(prefix) else { continue }
            let rel = String(full.dropFirst(prefix.count))
            let folder = ImportScanGraphProvider.fold(rel, dropLast: true)
            guard !folder.isEmpty else { continue }
            var module = modules[folder] ?? .init(name: folder, path: folder)
            module.fileCount += 1
            if counted < Self.lineCountedFiles,
               ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) < 1_000_000,
               let text = try? String(contentsOf: url, encoding: .utf8) {
                counted += 1
                module.lines += text.reduce(0) { $1 == "\n" ? $0 + 1 : $0 }
            }
            modules[folder] = module
        }
        let sorted = modules.values.sorted { $0.fileCount != $1.fileCount ? $0.fileCount > $1.fileCount : $0.path < $1.path }
        return DependencyGraphSummary(tier: .tree, modules: Array(sorted.prefix(60)))
    }
}
