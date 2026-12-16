import Foundation
import Testing
@testable import Base
@testable import Perceive
@testable import KnowledgeBase

/// The two non-model writers into a board's working-memory cache (VOI-175):
/// the dispatch writer, which says what is in flight and what came back, and
/// the painter, which says what is already on the board.
///
/// The entry shapes are pinned here; the coordinators that produce them are
/// driven with a recording writer in `LookupCoordinatorTests` and
/// `AuthoringCoordinatorTests`.
struct WorkingMemoryWritersTests {

    private static let runID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!

    private static func unit(_ kind: LookupUnit.Kind, title: String = "", body: String = "",
                             evidence: [String] = [])
        -> LookupUnit {
        LookupUnit(kind: kind, title: title, body: body, evidence: evidence)
    }

    @Test("a brief that leaves reads as one in-flight line with its time and run")
    func inFlightLine() {
        let sent = Date(timeIntervalSince1970: 1_700_000_000)
        let text = DispatchMemoryEntry.inFlight(brief: "how long is the\nrunway?", sentAt: sent, runID: Self.runID)
        #expect(text.hasPrefix("In flight: how long is the runway? — sent "))
        #expect(text.hasSuffix(", run 11111111-2222-3333-4444-555555555555"))
        #expect(text.contains(DispatchMemoryEntry.time(sent)))
        #expect(DispatchMemoryEntry.id(runID: Self.runID) == "inflight-11111111-2222-3333-4444-555555555555")
        #expect(DispatchMemoryEntry.source == "dispatch")
    }

    @Test("the answer replaces it with the spoken line and the first claim")
    func answeredLine() {
        let units = [Self.unit(.steps, title: "How it runs"),
                     Self.unit(.claim, title: "Six frames, 480 ms"),
                     Self.unit(.claim, title: "Not this one")]
        #expect(DispatchMemoryEntry.firstClaim(in: units) == "Six frames, 480 ms")
        #expect(DispatchMemoryEntry.answered(spoken: "The runway is six frames.",
                                             claim: DispatchMemoryEntry.firstClaim(in: units))
                == "Answered: The runway is six frames. — Six frames, 480 ms")
    }

    @Test("a claim with no title falls back to its body, and no claim at all leaves the line alone")
    func claimFallbacks() {
        #expect(DispatchMemoryEntry.firstClaim(in: [Self.unit(.claim, body: "The body says it.")])
                == "The body says it.")
        #expect(DispatchMemoryEntry.firstClaim(in: [Self.unit(.table, title: "Numbers")]) == nil)
        #expect(DispatchMemoryEntry.firstClaim(in: []) == nil)
        #expect(DispatchMemoryEntry.answered(spoken: "Done.", claim: nil) == "Answered: Done.")
    }

    @Test("a completed lookup becomes a generic durable brief")
    func completedLookupDurableBrief() {
        let answer = LookupAnswer(
            spoken: "Images are currently rejected.", detail: "detail",
            units: [
                Self.unit(.claim, title: "Images are refused", body: "The classifier accepts text and links.",
                          evidence: ["Sources/CanvasCore/PasteClassifier.swift:61"]),
                Self.unit(.steps, title: "Add an image item", body: "Persist and render it."),
            ]
        )

        #expect(DispatchMemoryEntry.durableBrief(request: "Support image paste", answer: answer) == """
        # DURABLE RESEARCH BRIEF
        ## Requested outcome
        Support image paste
        ## Answer
        Images are currently rejected.
        ## Findings
        - [claim] Images are refused — The classifier accepts text and links. [code: Sources/CanvasCore/PasteClassifier.swift:61]
        - [steps] Add an image item — Persist and render it.
        ## Useful continuations
        - Explain, verify, compare, or implement any finding above.
        - Continue this topic through the board's existing background-agent session; do not start duplicate research.
        """)
    }

    @Test("an island that lands reads as its title, its claim, and one line per unit kind")
    func islandEntry() {
        let units = [Self.unit(.claim, title: "Six frames, 480 ms"),
                     Self.unit(.structure, title: "The pipeline"),
                     Self.unit(.claim, title: "A second claim"),
                     Self.unit(.table, title: "")]
        let text = PainterMemoryEntry.text(title: "The speech runway", claim: "Six frames, 480 ms", units: units)
        #expect(text == """
        On the board: The speech runway
        Six frames, 480 ms
        - claim: Six frames, 480 ms
        - structure: The pipeline
        - table
        """)
        #expect(PainterMemoryEntry.id(islandID: "answer-7") == "island-answer-7")
        #expect(PainterMemoryEntry.source == "painter")
    }

    @Test("the writer upserts and removes through the store, off the caller's thread")
    func writerGoesThroughTheStore() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-writer-\(UUID().uuidString)", isDirectory: true)
        let store = FactStore(directory: dir)
        let boardID = UUID()
        let queue = DispatchQueue(label: "test.working-memory.writer")
        let writer = WorkingMemoryCacheWriter(store: store, queue: queue,
                                              clock: { Date(timeIntervalSince1970: 500) }, trace: { _ in })

        writer.upsert(boardID: boardID, id: "inflight-1", text: "In flight: x", source: "dispatch")
        writer.upsert(boardID: boardID, id: "island-a", text: "On the board: A", source: "painter")
        queue.sync {}
        var memory = try #require(try store.load(boardID: boardID))
        #expect(memory.cache.map(\.id).sorted() == ["inflight-1", "island-a"])
        #expect(memory.cache.first { $0.id == "inflight-1" }?.source == "dispatch")
        #expect(memory.cache.first { $0.id == "inflight-1" }?.writtenAt == Date(timeIntervalSince1970: 500))

        // The same id is replaced, not doubled, and the other writer's entry stays.
        writer.upsert(boardID: boardID, id: "inflight-1", text: "Answered: y", source: "dispatch")
        queue.sync {}
        memory = try #require(try store.load(boardID: boardID))
        #expect(memory.cache.count == 2)
        #expect(memory.cache.first { $0.id == "inflight-1" }?.text == "Answered: y")

        writer.remove(boardID: boardID, id: "inflight-1")
        queue.sync {}
        memory = try #require(try store.load(boardID: boardID))
        #expect(memory.cache.map(\.id) == ["island-a"])
        #expect(memory.disk == "")
    }

    // VOI-202 removed the working memory setting: the writer always writes.
}
