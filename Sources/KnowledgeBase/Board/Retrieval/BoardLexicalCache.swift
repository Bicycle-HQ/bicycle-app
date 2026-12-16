import Foundation

// A board's own in-memory FTS5 index answers in ~0.3-2.1 ms vs 19-1,181 ms for the shared on-disk table.

/// Same tokenizer, columns, BM25 weights and MATCH as the disk query; rarity is judged within the
/// board. Implemented in JournalKit because `CanvasCore` never links SQLite.
public protocol BoardLexicalCaching: AnyObject, Sendable {
    /// Off the voice path. Returns at once when already built or a build is in flight.
    func preload(boardID: UUID)
    func isResident(boardID: UUID) -> Bool
    func tracksChanges(boardID: UUID) -> Bool
    func upsert(boardID: UUID, chunks: [BoardChunk])
    func remove(boardID: UUID, ids: [Int64])
    func release(boardID: UUID)
    func invalidate(boardID: UUID)
    /// BM25 order; `nil` when not built.
    func lexicalChunkIDs(boardID: UUID, query: String, limit: Int) throws -> [Int64]?
}

public enum BoardLexicalSource: String, Sendable, Equatable {
    case memory
    /// Only a retriever built with no lexical cache, which the app never builds.
    case disk
    /// Keyword search is switched off, or the in-memory index is not built or its query failed.
    case off
}
