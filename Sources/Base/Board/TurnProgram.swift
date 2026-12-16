import Foundation

/// The island block the person had highlighted or clicked when they spoke.
public struct TurnAnchor: Sendable, Equatable {
    public let islandID: String
    public let blockID: String

    public init(islandID: String, blockID: String) {
        self.islandID = islandID
        self.blockID = blockID
    }

    public var address: Address { Address(surface: islandID, part: blockID) }
}

/// Shipped cut-offs, kept as `JevThresholds`' defaults; `Decide.plan` decides every turn.
public enum TurnProgram {
    public static let collaborateOnBoardThreshold = 0.6
    public static let choiceConfidenceFloor = 0.5
    /// Sizes 1–2 are spoken, 3–5 build an island; 2.5 sends a 2/3 split to the level it leans to (hand-picked).
    public static let answerSizeIslandFrom = 2.5
}
