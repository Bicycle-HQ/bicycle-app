import Foundation
import Synchronization
import Base
import KnowledgeBase

/// The web's repo knowledge bases in the shared in-memory retrieval index. Boards that share a repo
/// resolve to one owner id. With an embedder, chunks embed in the background; without one search is
/// keyword-only. The index worker never embeds: a network embedder cannot answer synchronously.
final class EngineRepoKnowledge: Sendable {
    let service: BoardRetrievalService
    private let embedder: CloudBoardEmbedder?
    private let trace: @Sendable (String) -> Void
    private let synced = Mutex<[String: KnowledgeBaseAnswer]>([:])

    init(settings: EngineSettingsBox, embedder: CloudBoardEmbedder? = nil,
         trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.embedder = embedder
        self.trace = trace
        service = BoardRetrievalService(store: InMemoryBoardChunkStore(), indexEmbedder: NoBoardEmbedder(),
                                        queryEmbedder: embedder ?? NoBoardEmbedder(), documents: { _, _ in [] },
                                        trace: trace)
        owners = { boardID, _ in
            let current = settings.current
            guard let repo = current.repo(for: boardID), current.repoKnowledge[repo.lowercased()] != nil
            else { return [] }
            return [EngineRepoKnowledge.ownerID(repo: repo)]
        }
        service.index.setKnowledgeOwners(owners)
    }

    private let owners: @Sendable (UUID, String?) -> [UUID]

    /// Stable per `owner/name`, case ignored.
    static func ownerID(repo: String) -> UUID {
        // SHA-256 of the name (the index's own hash), as a UUID.
        let hex = Array(BoardChunk.embeddingKey(title: "", text: "web-repo:\(repo.lowercased())").prefix(32))
        let text = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { String(hex[$0]) }.joined(separator: "-")
        return UUID(uuidString: text) ?? UUID()
    }

    /// Indexes every knowledge base that is new or changed, and empties the ones no longer sent.
    /// Called after each settings change.
    func sync(_ settings: CoreAssemblerSettings) {
        let wanted = settings.repoKnowledge
        let (changed, dropped) = synced.withLock { held -> ([String: KnowledgeBaseAnswer], [String]) in
            let changed = wanted.filter { held[$0.key] != $0.value }
            let dropped = held.keys.filter { wanted[$0] == nil }
            held = wanted
            return (changed, dropped)
        }
        let now = Date()
        for (repo, answer) in changed {
            let owner = Self.ownerID(repo: repo)
            let sources = answer.documents(ownerID: owner, at: now).map { Self.source($0, repo: repo) }
            for kind in [BoardSourceKind.overview, .subsystem, .flow] {
                service.index.submit(.replaceKind(boardID: owner, kind: kind,
                                                  sources: sources.filter { $0.kind == kind }))
            }
        }
        for repo in dropped {
            for kind in [BoardSourceKind.overview, .subsystem, .flow] {
                service.index.submit(.replaceKind(boardID: Self.ownerID(repo: repo), kind: kind, sources: []))
            }
        }
        // Owners are cached per board; a board whose repo or knowledge base changed resolves again.
        service.index.setKnowledgeOwners(owners)
        guard let embedder, !changed.isEmpty else { return }
        let owners = changed.keys.map(Self.ownerID(repo:))
        Task { [self] in
            await service.index.drain()
            for owner in owners { await embedChunks(owner: owner, embedder: embedder) }
        }
    }

    /// Embeds the owner's chunks with no vector for the embedder's revision, a batch at a time,
    /// then drops the owner's cached vectors. Stops at the first failed batch.
    func embedChunks(owner: UUID, embedder: CloudBoardEmbedder) async {
        let store = service.index.store
        let revision = embedder.revision
        var embedded = 0
        while true {
            guard let batch = try? store.boardChunksNeedingEmbedding(
                preferring: owner, revision: revision, limit: CloudBoardEmbedder.batchSize, documentsFirst: true),
                  !batch.isEmpty else { break }
            do {
                let vectors = try await embedder.embed(batch.map(\.embeddingText))
                let rows = zip(batch, vectors).map { chunk, vector in
                    BoardChunkEmbedding(chunkID: chunk.id, embeddingKey: chunk.embeddingKey, vector: vector ?? [])
                }
                try store.storeBoardChunkEmbeddings(rows, revision: revision)
                embedded += rows.count
            } catch {
                trace("board embedder chunks owner=\(owner.uuidString.prefix(8)) stopped after \(embedded) — "
                      + error.localizedDescription)
                break
            }
        }
        service.cache.invalidate(boardID: owner)
        if embedded > 0 { trace("board embedder chunks owner=\(owner.uuidString.prefix(8)) embedded=\(embedded)") }
    }

    /// The board's retriever when it works in a repo, else nil. Owners resolve per query, so it
    /// finds documents once they arrive.
    func retriever(boardID: UUID?, settings: CoreAssemblerSettings) -> (any BoardRetrieving)? {
        guard let boardID, settings.repo(for: boardID) != nil else { return nil }
        return service.retriever(boardID: boardID)
    }

    /// Its provenance names the repo and the document, since the web keeps no file for it.
    static func source(_ document: BoardDocument, repo: String) -> BoardRetrievalSource {
        BoardRetrievalSource(boardID: document.boardID, sourceID: document.sourceID, kind: document.kind.sourceKind,
                             provenance: "\(repo) knowledge base: \(document.kind.rawValue)/\(document.docID)",
                             title: document.title, text: document.markdown, recordedAt: document.updatedAt)
    }
}
