import Foundation

/// One workspace `~/.canvas-mac/Slides` with every deck in `slides/<id>/`; packages install at
/// first use into a temporary folder and swap in, so the old install serves until done.
public struct SlidesWorkspace: Sendable, Equatable {
    public let folder: URL

    public init(folder: URL) {
        self.folder = folder.standardizedFileURL
    }

    public static var shared: SlidesWorkspace { SlidesWorkspace(folder: SupportDirectories.slidesDirectory) }

    public static let template: URL? = {
        let fileManager = FileManager.default
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("SlidesWorkspace", isDirectory: true),
           fileManager.fileExists(atPath: bundled.appendingPathComponent(lockfileName).path) {
            return bundled
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let checkout = root.appendingPathComponent("Resources/SlidesWorkspace", isDirectory: true)
        return fileManager.fileExists(atPath: checkout.appendingPathComponent(lockfileName).path) ? checkout : nil
    }()

    static let lockfileName = "package-lock.json"
    static let installedLockName = ".bicycle-installed-lock.json"
    /// Folders that hold the person's work: only missing pieces are added.
    static let personFolders: Set<String> = ["slides", "assets"]
    /// About 250 MB of packages, 45 MB of downloads, and room to spare.
    public static let requiredFreeBytes: Int64 = 700_000_000

    public enum Phase: String, Sendable, Equatable {
        case settingUp = "Setting up slides"
        case checkingNode = "Checking Node.js"
        case downloading = "Downloading"
        case installing = "Installing"
        case starting = "Starting"
    }

    public enum InstallState: Sendable, Equatable {
        case missing
        case stale
        case current
    }

    public enum SetupError: Error, LocalizedError, Equatable {
        case noTemplate
        case lowDisk(needed: Int64, free: Int64)
        case step(Phase, String)

        public var errorDescription: String? {
            switch self {
            case .noTemplate: return "This copy of Bicycle has no slide template."
            case let .lowDisk(needed, free):
                let format = { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
                return "Slides need \(format(needed)) of free disk space; \(format(free)) is free."
            case let .step(phase, detail):
                let what = phase == .downloading ? "Downloading the slide packages failed"
                    : "Installing the slide packages failed"
                return detail.isEmpty ? "\(what)." : "\(what): \(detail)"
            }
        }
    }

    var nodeModules: URL { folder.appendingPathComponent("node_modules", isDirectory: true) }

    public var hasPackages: Bool {
        FileManager.default.fileExists(atPath: nodeModules.appendingPathComponent(".bin").path)
    }

    public var installState: InstallState {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: nodeModules.appendingPathComponent(".bin").path) else { return .missing }
        guard let template = Self.template,
              let shipped = try? Data(contentsOf: template.appendingPathComponent(Self.lockfileName)),
              let installed = try? Data(contentsOf: nodeModules.appendingPathComponent(Self.installedLockName))
        else { return .stale }
        return shipped == installed ? .current : .stale
    }

    /// A different template lockfile replaces Canvas's files; otherwise only missing files are added, so a running server sees no change.
    public func syncTemplate() throws {
        guard let template = Self.template else { throw SetupError.noTemplate }
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        let shipped = try Data(contentsOf: template.appendingPathComponent(Self.lockfileName))
        let current = (try? Data(contentsOf: folder.appendingPathComponent(Self.lockfileName))) == shipped
        for name in try fileManager.contentsOfDirectory(atPath: template.path) where name != ".DS_Store" {
            let source = template.appendingPathComponent(name)
            let target = folder.appendingPathComponent(name)
            if current || Self.personFolders.contains(name) {
                try addMissing(from: source, to: target)
                continue
            }
            if fileManager.fileExists(atPath: target.path) || isSymlink(target) {
                try fileManager.removeItem(at: target)
            }
            try fileManager.copyItem(at: source, to: target)
        }
    }

    private func addMissing(from source: URL, to target: URL) throws {
        let fileManager = FileManager.default
        var isFolder: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isFolder) else { return }
        if !fileManager.fileExists(atPath: target.path) {
            try fileManager.copyItem(at: source, to: target)
            return
        }
        guard isFolder.boolValue else { return }
        for name in try fileManager.contentsOfDirectory(atPath: source.path) where name != ".DS_Store" {
            try addMissing(from: source.appendingPathComponent(name), to: target.appendingPathComponent(name))
        }
    }

    private func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    public func installedBytes() -> Int64 { Self.bytes(under: nodeModules) }

    public func totalBytes() -> Int64 { Self.bytes(under: folder) }

    static func bytes(under folder: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey]) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            let values = try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .isRegularFileKey])
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    public func remove() throws {
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Install

    /// Blocking. `npm cache add` from the lockfile URLs, then `npm ci --offline` with install scripts off (fsevents ships its binary).
    public func install(node: SlidesNode, cancel: ProcessRunner.CancelToken? = nil,
                        phase: @escaping @Sendable (Phase) -> Void,
                        log: @escaping @Sendable (String) -> Void) throws {
        guard let template = Self.template else { throw SetupError.noTemplate }
        let fileManager = FileManager.default
        let parent = folder.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        let free = Self.freeBytes(at: parent)
        if let free, free < Self.requiredFreeBytes {
            throw SetupError.lowDisk(needed: Self.requiredFreeBytes, free: free)
        }
        let staging = parent.appendingPathComponent(".slides-install-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? fileManager.removeItem(at: staging) }
        try fileManager.createDirectory(at: staging, withIntermediateDirectories: true)
        for name in ["package.json", Self.lockfileName] {
            try fileManager.copyItem(at: template.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        let lockfile = try Data(contentsOf: template.appendingPathComponent(Self.lockfileName))
        let cache = staging.appendingPathComponent(".npm-cache").path
        let environment = [
            "PATH": node.path(after: ProcessInfo.processInfo.environment["PATH"]),
            "npm_config_update_notifier": "false", "npm_config_fund": "false", "npm_config_audit": "false",
        ]

        let urls = try Self.downloadURLs(lockfile: lockfile)
        phase(.downloading)
        log("Downloading \(urls.count) packages")
        try run(node.npm, ["cache", "add", "--cache", cache, "--fetch-retries", "1",
                       "--fetch-timeout", "30000"] + urls,
                in: staging, environment: environment, step: .downloading, cancel: cancel, log: log)

        phase(.installing)
        log("Installing packages")
        try run(node.npm, ["ci", "--offline", "--cache", cache, "--ignore-scripts", "--no-audit",
                       "--no-fund", "--loglevel", "warn"],
                in: staging, environment: environment, step: .installing, cancel: cancel, log: log)
        let built = staging.appendingPathComponent("node_modules", isDirectory: true)
        try lockfile.write(to: built.appendingPathComponent(Self.installedLockName))

        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        if fileManager.fileExists(atPath: nodeModules.path) {
            // One atomic swap: the server never sees a half-installed folder.
            guard renamex_np(built.path, nodeModules.path, UInt32(RENAME_SWAP)) == 0 else {
                throw SetupError.step(.installing, String(cString: strerror(errno)))
            }
        } else {
            try fileManager.moveItem(at: built, to: nodeModules)
        }
        try node.record(in: folder)
        log("Installed with Node \(node.version) at \(node.node.path)")
    }

    private func run(_ npm: URL, _ arguments: [String], in folder: URL, environment: [String: String],
                     step: Phase, cancel: ProcessRunner.CancelToken?, log: @escaping @Sendable (String) -> Void) throws {
        let output: ProcessRunner.Output
        do {
            output = try ProcessRunner.run(
                binary: npm.path, args: arguments, idleTimeout: 600, readerGrace: 2, label: "slides-install",
                currentDirectory: folder, environmentOverrides: environment, cancellation: cancel,
                onStdoutLine: { log($0) })
        } catch {
            throw SetupError.step(step, error.localizedDescription)
        }
        let errors = String(decoding: output.stderr, as: UTF8.self)
            .split(separator: "\n").map(String.init).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        errors.suffix(20).forEach(log)
        guard output.status == 0 else {
            throw SetupError.step(step, Self.reason(in: errors))
        }
    }

    static func reason(in lines: [String]) -> String {
        let errors = lines.filter { $0.hasPrefix("npm error") }
            .map { $0.replacingOccurrences(of: "npm error ", with: "") }
            .filter { !$0.hasPrefix("A complete log") && !$0.hasPrefix("Log files") && !$0.contains("/_logs/") }
        if let network = errors.first(where: { $0.contains("ENOTFOUND") || $0.contains("ECONNREFUSED")
            || $0.contains("ETIMEDOUT") || $0.contains("EAI_AGAIN") || $0.contains("network") }) {
            return "no connection to the package registry (\(network.prefix(160)))"
        }
        return errors.first.map { String($0.prefix(200)) } ?? ""
    }

    /// Leaves out packages for another OS, CPU or libc, and ones bundled inside another package's tarball.
    static func downloadURLs(lockfile: Data) throws -> [String] {
        guard let root = try JSONSerialization.jsonObject(with: lockfile) as? [String: Any],
              let packages = root["packages"] as? [String: [String: Any]] else {
            throw SetupError.step(.downloading, "the slide template's lockfile is unreadable")
        }
        func allows(_ entry: [String: Any], _ key: String, _ mine: String) -> Bool {
            guard let list = entry[key] as? [String], !list.isEmpty else { return true }
            let wanted = list.filter { !$0.hasPrefix("!") }
            if !wanted.isEmpty { return wanted.contains(mine) }
            return !list.contains("!" + mine)
        }
        var skipped: [String] = []
        var urls: [String] = []
        for path in packages.keys.sorted() where !path.isEmpty {
            let entry = packages[path] ?? [:]
            if skipped.contains(where: { path.hasPrefix($0 + "/") }) { continue }
            guard allows(entry, "os", "darwin"), allows(entry, "cpu", "arm64"), entry["libc"] == nil else {
                skipped.append(path)
                continue
            }
            guard entry["inBundle"] as? Bool != true, let url = entry["resolved"] as? String else { continue }
            urls.append(url)
        }
        return urls
    }

    static func freeBytes(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }
}
