import Foundation

/// Which optional capabilities this host has, so Decide and Compose never offer what is absent.
public struct CapabilityFlags: Codable, Equatable, Sendable {
    public var hasEmbeddings: Bool
    public var hasSources: Bool
    public var hasAgents: Bool
    /// Speech, turn detection, embeddings on this machine.
    public var hasLocalModels: Bool
    public var hasFolders: Bool
    /// Bicycle Cloud keeps the boards (`/v1/boards`). Off by default; omitted from JSON when off.
    public var boardSync: Bool
    /// The host hands the core GitHub pull requests it read itself, so PR packs run with no folders. Omitted from JSON when off.
    public var hasSuppliedPullRequests: Bool

    public init(hasEmbeddings: Bool = false, hasSources: Bool = false, hasAgents: Bool = false,
                hasLocalModels: Bool = false, hasFolders: Bool = false, boardSync: Bool = false,
                hasSuppliedPullRequests: Bool = false) {
        self.hasEmbeddings = hasEmbeddings
        self.hasSources = hasSources
        self.hasAgents = hasAgents
        self.hasLocalModels = hasLocalModels
        self.hasFolders = hasFolders
        self.boardSync = boardSync
        self.hasSuppliedPullRequests = hasSuppliedPullRequests
    }

    private enum CodingKeys: String, CodingKey {
        case hasEmbeddings, hasSources, hasAgents, hasLocalModels, hasFolders, boardSync, hasSuppliedPullRequests
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hasEmbeddings = try c.decodeIfPresent(Bool.self, forKey: .hasEmbeddings) ?? false
        hasSources = try c.decodeIfPresent(Bool.self, forKey: .hasSources) ?? false
        hasAgents = try c.decodeIfPresent(Bool.self, forKey: .hasAgents) ?? false
        hasLocalModels = try c.decodeIfPresent(Bool.self, forKey: .hasLocalModels) ?? false
        hasFolders = try c.decodeIfPresent(Bool.self, forKey: .hasFolders) ?? false
        boardSync = try c.decodeIfPresent(Bool.self, forKey: .boardSync) ?? false
        hasSuppliedPullRequests = try c.decodeIfPresent(Bool.self, forKey: .hasSuppliedPullRequests) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(hasEmbeddings, forKey: .hasEmbeddings)
        try c.encode(hasSources, forKey: .hasSources)
        try c.encode(hasAgents, forKey: .hasAgents)
        try c.encode(hasLocalModels, forKey: .hasLocalModels)
        try c.encode(hasFolders, forKey: .hasFolders)
        if boardSync { try c.encode(boardSync, forKey: .boardSync) }
        if hasSuppliedPullRequests { try c.encode(hasSuppliedPullRequests, forKey: .hasSuppliedPullRequests) }
    }

    /// Conversation only, every model in the cloud.
    public static let webV1 = CapabilityFlags()

    public static let mac = CapabilityFlags(hasEmbeddings: true, hasSources: true, hasAgents: true,
                                            hasLocalModels: true, hasFolders: true)
}
