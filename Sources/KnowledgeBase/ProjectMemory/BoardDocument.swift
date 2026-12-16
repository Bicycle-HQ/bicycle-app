import Foundation

/// Rows of a kind no longer here (`module`) are skipped when read; `KnowledgeBaseCleanup` deletes
/// them.
public enum BoardDocumentKind: String, Sendable, Equatable, CaseIterable {
    case record
    case overview
    /// Id is the subsystem's slug.
    case subsystem
    /// Id is the flow's slug.
    case flow
    /// Id is the page's URL, so reloading the same page updates it.
    case page
    /// Id is the session's id; tool calls left out.
    case session

    public var sourceKind: BoardSourceKind {
        switch self {
        case .record: .record
        case .overview: .overview
        case .subsystem: .subsystem
        case .flow: .flow
        case .page: .source
        case .session: .record
        }
    }
}

/// The journal's `board_documents` row is the source of truth; the file and index chunks are written from it.
public struct BoardDocument: Sendable, Equatable {
    public let boardID: UUID
    public let docID: String
    public let kind: BoardDocumentKind
    public var title: String
    public var markdown: String
    public var jobID: String?
    public let createdAt: Date
    public var updatedAt: Date

    public init(boardID: UUID, docID: String, kind: BoardDocumentKind, title: String, markdown: String,
                jobID: String?, createdAt: Date, updatedAt: Date) {
        self.boardID = boardID
        self.docID = docID
        self.kind = kind
        self.title = title
        self.markdown = markdown
        self.jobID = jobID
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// Also the id the archivist is shown when it may revise the document.
    public var sourceID: String { "\(kind.rawValue):\(docID)" }

    public func retrievalSource(file: URL) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: boardID, sourceID: sourceID, kind: kind.sourceKind,
                             provenance: kind == .page ? docID : file.path,
                             title: title, text: markdown, recordedAt: updatedAt)
    }
}

/// The protocol lives here so `CanvasCore` never links SQLite.
public protocol BoardDocumentStore: Sendable {
    /// Writes nothing for a deleted board.
    func upsertBoardDocument(_ document: BoardDocument) throws
    func boardDocuments(boardID: UUID, kind: BoardDocumentKind?) throws -> [BoardDocument]
    func removeBoardDocuments(boardID: UUID, kind: BoardDocumentKind, docIDs: [String]) throws
    /// A store with transactions writes all of it or none.
    func applyBoardDocuments(boardID: UUID, upserting documents: [BoardDocument],
                             removing: [BoardDocumentKind: [String]]) throws
}

/// Only `KnowledgeBaseCleanup` calls it.
public protocol LegacyBoardDocumentStore: Sendable {
    /// `boardIDs` nil means every board.
    func removeLegacyBoardDocuments(kind: String, boardIDs: [UUID]?) throws -> [UUID: [String]]
}

extension BoardDocumentStore {
    /// Without transactions: removals first, then upserts.
    public func applyBoardDocuments(boardID: UUID, upserting documents: [BoardDocument],
                                    removing: [BoardDocumentKind: [String]]) throws {
        for (kind, docIDs) in removing.sorted(by: { $0.key.rawValue < $1.key.rawValue }) where !docIDs.isEmpty {
            try removeBoardDocuments(boardID: boardID, kind: kind, docIDs: docIDs)
        }
        for document in documents { try upsertBoardDocument(document) }
    }
}
