import Foundation
import Testing
@testable import Base
@testable import Stage

@Suite("CanvasCoordinatorRegistry")
struct CanvasCoordinatorRegistryTests {
    @MainActor
    static func coordinator(_ id: UUID) -> BoardCanvasCoordinator {
        BoardCanvasCoordinator(boardID: id, sessionID: "s", events: [], appendEvent: { _ in },
                               narrationSink: { _ in }, sendToPage: { _, _ in })
    }

    @Test("register, look up, unregister")
    @MainActor
    func roundTrip() {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let c = Self.coordinator(id)
        registry.register(c, for: id)
        #expect(registry.coordinator(for: id) === c)
        registry.unregister(id)
        #expect(registry.coordinator(for: id) == nil)
    }

    @Test("the registry holds the coordinator weakly")
    @MainActor
    func weakReference() {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        do {
            let c = Self.coordinator(id)
            registry.register(c, for: id)
            #expect(registry.coordinator(for: id) != nil)
        }
        #expect(registry.coordinator(for: id) == nil, "a closed board's coordinator is not kept alive by the registry")
    }

    @Test("the summary string is readable off the main actor and cleared on unregister")
    @MainActor
    func summaryString() async {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        registry.updateSummary("nodes: auth", for: id)
        let read = await Task.detached { registry.summary(for: id) }.value
        #expect(read == "nodes: auth")
        registry.unregister(id)
        #expect(registry.summary(for: id) == nil)
    }

    @Test("narration keeps the last 5 sentences, oldest dropped, readable off the main actor, cleared on unregister")
    @MainActor
    func narrationRing() async {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        for i in 1...6 {
            registry.appendNarration("sentence \(i)", for: id)
        }
        let read = await Task.detached { registry.narration(for: id) }.value
        #expect(read == ["sentence 2", "sentence 3", "sentence 4", "sentence 5", "sentence 6"],
                "the oldest sentence is dropped and order is preserved, oldest first")
        registry.unregister(id)
        #expect(registry.narration(for: id).isEmpty)
    }

    @Test("expireNarration drops stale sentences without unregistering the board")
    @MainActor
    func expireNarration() {
        let clock = ManualNarrationClock()
        let registry = CanvasCoordinatorRegistry(now: clock.now)
        let id = UUID()
        let c = Self.coordinator(id)
        registry.register(c, for: id)
        registry.appendNarration("user moved the Login Flow node", for: id)
        clock.advance(CanvasCoordinatorRegistry.narrationRetention + 1)
        registry.expireNarration(for: id)
        #expect(registry.narration(for: id).isEmpty)
        #expect(registry.coordinator(for: id) === c, "expiring narration must not unregister the board")
    }

    /// Same reason the summary is mirrored here: the per-turn prompt closure is nonisolated and synchronous,
    /// and `coordinator(for:)` is not.
    @Test("the selection mirror is readable off the main actor, cleared by a clear and by unregister")
    @MainActor
    func selectionMirror() async {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let anchor = IslandDocument.Anchor(islandID: "answer-1", block: "p1")
        let sketch = [SketchSelection(id: "n1", label: "Login")]

        registry.updateSelection(anchor: anchor, text: "why", sketch: sketch, for: id)
        let read = await Task.detached {
            (registry.islandSelection(for: id)?.anchor, registry.sketchSelection(for: id))
        }.value
        #expect(read.0 == anchor)
        #expect(read.1 == sketch)
        #expect(registry.islandSelection(for: id)?.text == "why")

        registry.updateSelection(anchor: nil, text: nil, sketch: [], for: id)
        #expect(registry.islandSelection(for: id) == nil)
        #expect(registry.sketchSelection(for: id).isEmpty)

        registry.updateSelection(anchor: anchor, text: "why", sketch: sketch, for: id)
        registry.unregister(id)
        #expect(registry.islandSelection(for: id) == nil)
        #expect(registry.sketchSelection(for: id).isEmpty)
    }

    /// A paste has the same lifetime as a selection and lives on the same lock for the same reason: the
    /// per-turn prompt closure and the gate's seal both read it from a nonisolated context.
    @Test("the pasted item is readable off the main actor, replaced by a new paste, cleared on unregister")
    @MainActor
    func pastedItemMirror() async {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let link = PastedItem(kind: .link, text: "https://example.com/pull/22", pullRequestNumber: 22,
                              pastedAt: Date(timeIntervalSince1970: 1))
        #expect(registry.pastedItem(for: id) == nil, "a board nobody has pasted on holds nothing")

        registry.updatePastedItem(link, for: id)
        let read = await Task.detached { registry.pastedItem(for: id) }.value
        #expect(read == link)

        // One at a time: a second paste replaces the first rather than joining it.
        let note = PastedItem(kind: .text, text: "a paragraph", pastedAt: Date(timeIntervalSince1970: 2))
        registry.updatePastedItem(note, for: id)
        #expect(registry.pastedItem(for: id) == note)

        // The conversation ending drops it — the explicit clear the voice model calls at stop.
        registry.updatePastedItem(nil, for: id)
        #expect(registry.pastedItem(for: id) == nil)

        registry.updatePastedItem(note, for: id)
        registry.unregister(id)
        #expect(registry.pastedItem(for: id) == nil)
    }
}
