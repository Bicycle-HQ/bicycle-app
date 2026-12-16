import Foundation

// Board-memory models, downloaded once from Hugging Face at a pinned revision. Speech models use FluidAudio's downloader.

public struct LocalModelSpec: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let repository: String
    /// A change is a new model: its vectors are a new revision and the boards re-embed.
    public let revision: String
    public let files: [String]
    public let approximateBytes: Int64

    public init(id: String, displayName: String, repository: String, revision: String,
                files: [String], approximateBytes: Int64) {
        self.id = id
        self.displayName = displayName
        self.repository = repository
        self.revision = revision
        self.files = files
        self.approximateBytes = approximateBytes
    }

    public func url(for file: String) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")!
    }

    public var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".canvas-mac/models", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent(revision, isDirectory: true)
    }

    #if !os(WASI)
    /// Fetched at build time by `scripts/fetch-assets.sh`. `nil` under `swift run` and in builds without it.
    public var bundledDirectory: URL? {
        guard let resources = Bundle.main.resourceURL else { return nil }
        let directory = resources.appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(id, isDirectory: true)
        return LocalModelFiles(spec: self, directory: directory).isComplete ? directory : nil
    }
    #endif
}

#if !os(WASI)
public struct LocalModelFiles: Sendable {
    public let spec: LocalModelSpec
    public let directory: URL

    public init(spec: LocalModelSpec, directory: URL? = nil) {
        self.spec = spec
        self.directory = directory ?? spec.bundledDirectory ?? spec.defaultDirectory
    }

    /// Never deleted.
    public var isBundled: Bool {
        spec.bundledDirectory?.standardizedFileURL == directory.standardizedFileURL
    }

    /// A `.partial` file means an interrupted fetch.
    public var isComplete: Bool {
        let manager = FileManager.default
        for file in spec.files {
            let path = directory.appendingPathComponent(file).path
            guard let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber,
                  size.int64Value > 0,
                  !manager.fileExists(atPath: path + ".partial") else { return false }
        }
        return true
    }

    public var bytesOnDisk: Int64 {
        guard let walker = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        else { return 0 }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        }
        return total
    }

    /// Each file lands under a `.partial` name first, so an interrupted fetch never looks complete.
    public func download(fetch: @Sendable (URL, URL) async throws -> Void = LocalModelFiles.urlSessionFetch)
        async throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        for file in spec.files {
            try Task.checkCancellation()
            let destination = directory.appendingPathComponent(file)
            if let size = (try? manager.attributesOfItem(atPath: destination.path))?[.size] as? NSNumber,
               size.int64Value > 0 { continue }
            let partial = URL(fileURLWithPath: destination.path + ".partial")
            try? manager.removeItem(at: partial)
            try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await fetch(spec.url(for: file), partial)
            try? manager.removeItem(at: destination)
            try manager.moveItem(at: partial, to: destination)
        }
    }

    public func delete() {
        guard !isBundled else { return }
        try? FileManager.default.removeItem(at: directory)
    }

    public func removeDownloadedCopies() -> (names: [String], bytes: Int64) {
        guard isBundled else { return ([], 0) }
        let parent = spec.defaultDirectory.deletingLastPathComponent()
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        var names: [String] = []
        var bytes: Int64 = 0
        for folder in folders {
            guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let size = LocalModelFiles(spec: spec, directory: folder).bytesOnDisk
            guard (try? manager.removeItem(at: folder)) != nil else { continue }
            names.append(folder.lastPathComponent)
            bytes += size
        }
        return (names, bytes)
    }

    /// Does nothing unless this folder is complete and laid out as `<spec.id>/<spec.revision>`.
    public func removeOtherRevisions() -> (names: [String], bytes: Int64) {
        let parent = directory.deletingLastPathComponent()
        guard isComplete, directory.lastPathComponent == spec.revision,
              parent.lastPathComponent == spec.id else { return ([], 0) }
        let manager = FileManager.default
        let siblings = (try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey]))
            ?? []
        var names: [String] = []
        var bytes: Int64 = 0
        for sibling in siblings where sibling.lastPathComponent != spec.revision {
            guard (try? sibling.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            let size = LocalModelFiles(spec: spec, directory: sibling).bytesOnDisk
            guard (try? manager.removeItem(at: sibling)) != nil else { continue }
            names.append(sibling.lastPathComponent)
            bytes += size
        }
        return (names, bytes)
    }

    public static let urlSessionFetch: @Sendable (URL, URL) async throws -> Void = { url, destination in
        let (temporary, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw URLError(.badServerResponse)
        }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
#endif

public enum LocalModelState: Equatable, Sendable {
    case notInstalled
    case installing(bytesOnDisk: Int64)
    case installed(bytesOnDisk: Int64)
    case failed(String)
}

public enum EmbedderLaunchPolicy {
    /// With RAG on and Granite missing, download at launch and retry a failed one. Nothing
    /// downloads without the board retrieval index.
    public static func installsAtLaunch(retrievalEnabled: Bool, hasRetrievalIndex: Bool,
                                         state: LocalModelState) -> Bool {
        guard retrievalEnabled, hasRetrievalIndex else { return false }
        switch state {
        case .notInstalled, .failed: return true
        case .installing, .installed: return false
        }
    }
}

public enum LocalModelDownloadFailures {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var failed: Set<String> = []

    public static func record(_ id: String, failed didFail: Bool) {
        lock.lock(); defer { lock.unlock() }
        if didFail { failed.insert(id) } else { failed.remove(id) }
    }

    public static func contains(_ id: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return failed.contains(id)
    }
}
