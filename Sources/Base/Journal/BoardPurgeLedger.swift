import Foundation

/// `rows` is the disk cost; `canvasObjects` how much canvas went with it.
public struct BoardPurge: Sendable, Equatable {
    /// Tombstone included.
    public let rows: Int
    public let canvasObjects: Int

    public init(rows: Int, canvasObjects: Int) {
        self.rows = rows
        self.canvasObjects = canvasObjects
    }

    public static let none = BoardPurge(rows: 0, canvasObjects: 0)
}

/// The tombstone is committed before any row is removed, so a crash in between still reads as deleted.
public protocol BoardPurgeLedger: Sendable {
    @discardableResult
    func purge(boardID: UUID, sessionID: String) throws -> BoardPurge
}

/// Clear Board: the board stays, so nothing is tombstoned; with `memory`, board memory, index and documents go too.
public protocol BoardClearLedger: Sendable {
    @discardableResult
    func clear(boardID: UUID, memory: Bool) throws -> BoardPurge
}

/// Rewrites every source row under the copy's ids in one transaction; the returned map rewrites the rest (`BoardIDRemap`).
public protocol BoardDuplicateLedger: Sendable {
    @discardableResult
    func duplicate(boardID: UUID, sessionID: String, to newBoardID: UUID,
                   sessionID newSessionID: String) throws -> BoardIDMap
}

/// Old UUID (lowercased) and old object id to their replacements.
public struct BoardIDMap: Sendable, Equatable {
    public var uuids: [String: UUID]
    public var names: [String: String]

    public init(uuids: [String: UUID] = [:], names: [String: String] = [:]) {
        self.uuids = uuids
        self.names = names
    }
}
