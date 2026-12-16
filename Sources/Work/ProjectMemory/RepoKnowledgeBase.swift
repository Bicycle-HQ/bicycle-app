import CryptoKit
import Foundation
import Runtime

/// The base and each worktree overlay are owners: deterministic UUIDs used wherever a board ID is, with files
/// under `repos/<repoID>/`. Computing an owner ID registers it in `repos/owners.json` so it resolves after a restart.
public enum RepoKnowledgeBase {

    /// Fixed forever: changing it moves every repo's rows to new owners.
    public static let namespace = UUID(uuidString: "6B1D9F3E-2C4A-5E8B-9A70-C4E5F1D2B3A6")!

    public static func baseOwnerID(repoID: String, in repos: URL = SupportDirectories.reposDirectory) -> UUID {
        register(uuidV5("base:\(repoID)"), relative: "\(repoID)/base", in: repos)
    }

    public static func overlayOwnerID(repoID: String, worktreeID: String,
                                      in repos: URL = SupportDirectories.reposDirectory) -> UUID {
        register(uuidV5("overlay:\(repoID):\(worktreeID)"), relative: "\(repoID)/overlays/\(worktreeID)",
                 in: repos)
    }

    /// Its worktree's overlay, when it has one, then its repository's base.
    public static func knowledgeOwners(folder: String,
                                       in repos: URL = SupportDirectories.reposDirectory) -> [UUID] {
        guard !folder.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let identity = RepoIdentity.resolve(folder: folder)
        let overlay = identity.worktreeID.map { overlayOwnerID(repoID: identity.repoID, worktreeID: $0, in: repos) }
        return (overlay.map { [$0] } ?? []) + [baseOwnerID(repoID: identity.repoID, in: repos)]
    }

    /// `repos/<id>/base`.
    public static func baseDirectory(repoID: String, in repos: URL = SupportDirectories.reposDirectory) -> URL {
        repoDirectory(repoID: repoID, in: repos).appendingPathComponent("base", isDirectory: true)
    }

    /// `repos/<id>/overlays/<wid>`.
    public static func overlayDirectory(repoID: String, worktreeID: String,
                                        in repos: URL = SupportDirectories.reposDirectory) -> URL {
        repoDirectory(repoID: repoID, in: repos).appendingPathComponent("overlays", isDirectory: true)
            .appendingPathComponent(worktreeID, isDirectory: true)
    }

    /// `repos/<id>/`.
    public static func repoDirectory(repoID: String, in repos: URL = SupportDirectories.reposDirectory) -> URL {
        repos.appendingPathComponent(repoID, isDirectory: true)
    }

    // MARK: - repo.json

    public static func recordURL(repoID: String, in repos: URL = SupportDirectories.reposDirectory) -> URL {
        repoDirectory(repoID: repoID, in: repos).appendingPathComponent("repo.json")
    }

    /// `nil` when there is no `repo.json` or it does not decode.
    public static func readRecord(repoID: String, in repos: URL = SupportDirectories.reposDirectory) -> RepoRecord? {
        guard let data = try? Data(contentsOf: recordURL(repoID: repoID, in: repos)) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(RepoRecord.self, from: data)
    }

    /// Atomic write, creating `repos/<id>/` as needed.
    public static func writeRecord(_ record: RepoRecord, repoID: String,
                                   in repos: URL = SupportDirectories.reposDirectory) throws {
        let url = recordURL(repoID: repoID, in: repos)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(record).write(to: url, options: .atomic)
    }

    // MARK: - Owner registry

    /// Owner ID → folder relative to the repos root. Loaded lazily; all under `lock`.
    nonisolated(unsafe) private static var registry: [String: [UUID: String]] = [:]
    private static let lock = NSLock()

    static func registryURL(in repos: URL) -> URL { repos.appendingPathComponent("owners.json") }

    /// Test seam: forgets the in-memory registry, as a restart does.
    static func resetInMemoryRegistry() {
        lock.lock()
        registry = [:]
        lock.unlock()
    }

    /// Caller holds `lock`.
    private static func loaded(_ repos: URL) -> [UUID: String] {
        if let owners = registry[repos.path] { return owners }
        var owners: [UUID: String] = [:]
        if let data = try? Data(contentsOf: registryURL(in: repos)),
           let stored = try? JSONDecoder().decode([String: String].self, from: data) {
            for (key, relative) in stored { if let id = UUID(uuidString: key) { owners[id] = relative } }
        }
        registry[repos.path] = owners
        return owners
    }

    private static func register(_ id: UUID, relative: String, in repos: URL) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        var owners = loaded(repos)
        guard owners[id] != relative else { return id }
        owners[id] = relative
        registry[repos.path] = owners
        let stored = Dictionary(uniqueKeysWithValues: owners.map { ($0.key.uuidString, $0.value) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: repos, withIntermediateDirectories: true)
            try encoder.encode(stored).write(to: registryURL(in: repos), options: .atomic)
        } catch {
            Archivist.emit("[canvas memory] repo owners could not be saved: \(error.localizedDescription)")
        }
        return id
    }

    static func registeredFolder(ownerID: UUID, in repos: URL) -> URL? {
        lock.lock()
        let relative = loaded(repos)[ownerID]
        lock.unlock()
        return relative.map { repos.appendingPathComponent($0, isDirectory: true) }
    }

    /// RFC 4122 §4.3 name-based UUID, version 5 (SHA-1).
    static func uuidV5(_ name: String) -> UUID {
        var data = withUnsafeBytes(of: namespace.uuid) { Data($0) }
        data.append(Data(name.utf8))
        var bytes = Array(Insecure.SHA1.hash(data: data).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

public struct RepoRecord: Codable, Sendable, Equatable {
    public struct Producer: Codable, Sendable, Equatable {
        public var harness: String
        public var model: String?
        public var effort: String?
        public var route: String?

        public init(harness: String, model: String?, effort: String?, route: String?) {
            self.harness = harness
            self.model = model
            self.effort = effort
            self.route = route
        }
    }

    public var repoKey: String
    public var originURL: String?
    public var defaultBranchRef: String?
    public var foldersSeen: [String]
    /// For the refresh debounce.
    public var lastBaseRunAt: Date?
    public var producer: Producer?

    public init(repoKey: String, originURL: String? = nil, defaultBranchRef: String? = nil,
                foldersSeen: [String] = [], lastBaseRunAt: Date? = nil, producer: Producer? = nil) {
        self.repoKey = repoKey
        self.originURL = originURL
        self.defaultBranchRef = defaultBranchRef
        self.foldersSeen = foldersSeen
        self.lastBaseRunAt = lastBaseRunAt
        self.producer = producer
    }

    enum CodingKeys: String, CodingKey {
        case repoKey, originURL, defaultBranchRef, foldersSeen, lastBaseRunAt, producer
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repoKey = try container.decode(String.self, forKey: .repoKey)
        originURL = try container.decodeIfPresent(String.self, forKey: .originURL)
        defaultBranchRef = try container.decodeIfPresent(String.self, forKey: .defaultBranchRef)
        foldersSeen = try container.decodeIfPresent([String].self, forKey: .foldersSeen) ?? []
        lastBaseRunAt = try container.decodeIfPresent(Date.self, forKey: .lastBaseRunAt)
        producer = try container.decodeIfPresent(Producer.self, forKey: .producer)
    }
}
