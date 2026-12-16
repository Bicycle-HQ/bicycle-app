import Foundation
import Testing
@testable import Base
@testable import Work
import Runtime
@testable import KnowledgeBase
@testable import Compose
@testable import JournalKit

// A board's queries also read its worktree overlay and repository base; an overlay note shadows the base note with the same docID for that board only; a pending overlay answers "Indexing in progress."

struct RepoRetrievalTests {
    static let boardA = UUID(uuidString: "00000000-0000-0000-0000-0000000A0001")!
    static let boardB = UUID(uuidString: "00000000-0000-0000-0000-0000000B0002")!
    static let base = UUID(uuidString: "00000000-0000-0000-0000-0000000BA5E0")!
    static let overlayA = UUID(uuidString: "00000000-0000-0000-0000-00000000F1A0")!
    static let at = Date(timeIntervalSince1970: 1_800_000_000)

    static func note(_ owner: UUID, _ slug: String, _ text: String) -> BoardRetrievalSource {
        BoardDocument(boardID: owner, docID: slug, kind: .subsystem, title: slug, markdown: text, jobID: nil,
                      createdAt: at, updatedAt: at)
            .retrievalSource(file: URL(fileURLWithPath: "/kb/\(owner.uuidString)/subsystems/\(slug).md"))
    }

    /// Board A is on a worktree with an overlay; board B on another worktree with none.
    static func owners(_ board: UUID) -> [UUID] {
        board == boardA ? [overlayA, base] : board == boardB ? [base] : []
    }

    static func indexed(_ sources: [BoardRetrievalSource]) async throws -> (Journal, BoardRetrievalIndex) {
        let journal = try Journal.inMemory()
        let index = BoardRetrievalIndex(store: journal, embedder: ConceptEmbedder(), code: { _, _ in [] },
                                        knowledgeOwners: { board, _ in Self.owners(board) }, trace: { _ in })
        sources.forEach(index.upsert)
        await index.drain()
        return (journal, index)
    }

    static func retrieve(_ journal: Journal, _ index: BoardRetrievalIndex, _ board: UUID,
                         _ query: String) async throws -> [BoardPassage] {
        try await BoardRetriever(store: journal, embedder: ConceptEmbedder(), cache: index.cache,
                                 knowledgeOwners: { Self.owners($0) }, trace: { _ in })
            .retrieve(boardID: board, query: query)
    }

    @Test("a board sees its repository's base notes beside its own sources")
    func boardSeesBaseNotes() async throws {
        let own = BoardRetrievalSource(boardID: Self.boardB, sourceID: "record:j1", kind: .record, provenance: "/p",
                                       title: "Job", text: "The job tuned the echo canceller.", recordedAt: Self.at)
        let (journal, index) = try await Self.indexed([
            own, Self.note(Self.base, "M01", "Echo canceller module: the base note."),
        ])
        let passages = try await Self.retrieve(journal, index, Self.boardB, "echo canceller")
        #expect(Set(passages.map(\.chunk.sourceID)) == ["record:j1", "subsystem:M01"])
        #expect(passages.first { $0.chunk.sourceID == "subsystem:M01" }?.chunk.boardID == Self.base)
    }

    @Test("an overlay note shadows the base note with the same docID for that board only")
    func overlayShadowsBaseForThatBoardOnly() async throws {
        let (journal, index) = try await Self.indexed([
            Self.note(Self.base, "M01", "Echo canceller module: the base note."),
            Self.note(Self.base, "M02", "Echo canceller tests: the base note."),
            Self.note(Self.overlayA, "M01", "Echo canceller module: the worktree's overlay note."),
        ])
        let passages = try await Self.retrieve(journal, index, Self.boardA, "echo canceller")
        let m01 = passages.filter { $0.chunk.sourceID == "subsystem:M01" }
        #expect(m01.count == 1)
        #expect(m01.first?.chunk.boardID == Self.overlayA)
        #expect(passages.contains { $0.chunk.sourceID == "subsystem:M02" && $0.chunk.boardID == Self.base })
    }

    @Test("a board on another worktree still sees the base note")
    func otherWorktreeBoardStillSeesBase() async throws {
        let (journal, index) = try await Self.indexed([
            Self.note(Self.base, "M01", "Echo canceller module: the base note."),
            Self.note(Self.overlayA, "M01", "Echo canceller module: the worktree's overlay note."),
        ])
        let passages = try await Self.retrieve(journal, index, Self.boardB, "echo canceller")
        #expect(passages.map(\.chunk.boardID) == [Self.base])
        #expect(index.knowledgeOwners(boardID: Self.boardA) == [Self.overlayA, Self.base])
    }

    @Test("a pending overlay adds exactly the line \"Indexing in progress.\" to the voice context")
    func pendingOverlaySaysIndexingInProgressOnly() throws {
        let context = VoiceContext(store: FactStore())
        let quiet = try context.assemble(sessionID: "s", boardID: Self.boardA, indexingInProgress: false).prompt
        let pending = try context.assemble(sessionID: "s", boardID: Self.boardA, indexingInProgress: true).prompt
        #expect(!quiet.contains("Indexing in progress."))
        #expect(pending.components(separatedBy: "Indexing in progress.").count == 2)
        #expect(pending.replacingOccurrences(of: "\nIndexing in progress.\n", with: "") == quiet)
    }
}
