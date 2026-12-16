import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-27 phase C, task E1 — `DeltaNarrator`. Turns a `CanvasObject` diff
// into ONE English clause a voice model can read aloud. Every case below is
// a golden string, pinned exactly: the voice model consumes this text
// verbatim, so a paraphrase that "means the same thing" is still a
// regression here.
//
// Priorities this suite locks in:
//   - a model-authored diff never narrates (the model doesn't narrate
//     itself — echoing its own hand back would be the canvas version of a
//     voice model interrupting itself, the same reasoning `DeltaCoalescer`
//     already applies at ingest)
//   - a new edge always resolves BOTH endpoints, falling back to the raw id
//     only when the label lookup has nothing for it — never dropping to the
//     generic sentence just because a label is unknown
//   - everything else that isn't cleanly liftable to one of the five
//     specific clauses below is the generic fallback, never a guess

@Suite("DeltaNarrator — one diff, one clause")
struct DeltaNarratorTests {

    static func node(
        id: String = "n1", frame: BoardRect = BoardRect(x: 0, y: 0, width: 10, height: 10),
        label: String? = "Box", author: CanvasObject.Author = .user
    ) -> CanvasObject {
        CanvasObject(id: id, kind: .node, frame: frame, label: label, author: author)
    }

    // MARK: - New edge

    @Test("a new edge with both endpoints resolvable narrates by label, not id")
    func newEdgeResolvableLabels() {
        let edge = CanvasObject(
            id: "e1", kind: .edge, frame: .zero, author: .user,
            edge: .init(from: "n1", to: "n2")
        )
        let labels = ["n1": "Start", "n2": "End"]
        let sentence = DeltaNarrator.narrate(before: nil, after: edge, labelFor: { labels[$0] })
        #expect(sentence == "user connected Start to End")
    }

    @Test("a new edge whose endpoints have no label falls back to the raw id, not the generic sentence")
    func newEdgeUnresolvableLabelsFallsBackToRawID() {
        let edge = CanvasObject(
            id: "e1", kind: .edge, frame: .zero, author: .user,
            edge: .init(from: "n1", to: "n2")
        )
        let sentence = DeltaNarrator.narrate(before: nil, after: edge, labelFor: { _ in nil })
        #expect(sentence == "user connected n1 to n2")
    }

    @Test("a new edge mixing a resolvable and an unresolvable endpoint resolves each independently")
    func newEdgeMixedResolution() {
        let edge = CanvasObject(
            id: "e1", kind: .edge, frame: .zero, author: .user,
            edge: .init(from: "n1", to: "n2")
        )
        let sentence = DeltaNarrator.narrate(before: nil, after: edge, labelFor: { $0 == "n1" ? "Start" : nil })
        #expect(sentence == "user connected Start to n2")
    }

    // MARK: - Moved node

    @Test("a frame-origin-only change narrates as moved, by label")
    func movedNode() {
        let before = Self.node()
        var after = before
        after.frame.origin = BoardPoint(x: 50, y: 0)
        #expect(DeltaNarrator.narrate(before: before, after: after) == "user moved the Box node")
    }

    // MARK: - Relabel

    @Test("a label-only change narrates as a relabel, old to new")
    func relabel() {
        let before = Self.node(label: "Box")
        var after = before
        after.label = "Container"
        #expect(DeltaNarrator.narrate(before: before, after: after) == "user relabeled Box to Container")
    }

    // MARK: - New node

    @Test("a brand-new non-edge object narrates as added, by kind and label")
    func newNode() {
        let node = Self.node(id: "n2", label: "Fresh")
        #expect(DeltaNarrator.narrate(before: nil, after: node) == "user added a node named Fresh")
    }

    @Test("a brand-new note narrates with its own kind name")
    func newNote() {
        let note = CanvasObject(id: "note-1", kind: .note, frame: BoardRect(x: 0, y: 0, width: 10, height: 10), label: "Reminder", author: .user)
        #expect(DeltaNarrator.narrate(before: nil, after: note) == "user added a note named Reminder")
    }

    // MARK: - Deleted

    @Test("after == nil narrates as removed, by the object's own label")
    func deleted() {
        let before = Self.node(label: "Box")
        #expect(DeltaNarrator.narrate(before: before, after: nil) == "user removed Box")
    }

    // MARK: - Ambiguous / unliftable -> generic fallback

    @Test("both label and frame changing at once is ambiguous and falls back to the generic sentence")
    func ambiguousMultiFieldChangeFallsBack() {
        let before = Self.node(label: "Box")
        var after = before
        after.label = "Container"
        after.frame.origin = BoardPoint(x: 99, y: 1)
        #expect(DeltaNarrator.narrate(before: before, after: after) == "user changed the drawing")
    }

    @Test("a new node with no label cannot be named, so it falls back to the generic sentence")
    func newNodeWithNoLabelFallsBack() {
        let node = Self.node(id: "n3", label: nil)
        #expect(DeltaNarrator.narrate(before: nil, after: node) == "user changed the drawing")
    }

    @Test("a size-only change is not a move and falls back to the generic sentence")
    func resizeOnlyFallsBack() {
        let before = Self.node()
        var after = before
        after.frame.size = BoardSize(width: 40, height: 40)
        #expect(DeltaNarrator.narrate(before: before, after: after) == "user changed the drawing")
    }

    @Test("both nil (no object on either side) narrates to nothing")
    func bothNilNarratesNothing() {
        #expect(DeltaNarrator.narrate(before: nil, after: nil) == nil)
    }

    // MARK: - Model-authored diffs never narrate

    @Test("a model-authored move never narrates — the model doesn't narrate itself")
    func modelAuthoredDiffReturnsNil() {
        let before = Self.node(author: .model)
        var after = before
        after.frame.origin = BoardPoint(x: 50, y: 0)
        #expect(DeltaNarrator.narrate(before: before, after: after) == nil)
    }

    @Test("a model-authored creation never narrates")
    func modelAuthoredCreationReturnsNil() {
        let node = Self.node(id: "n4", author: .model)
        #expect(DeltaNarrator.narrate(before: nil, after: node) == nil)
    }

    // MARK: - Batch variant

    @Test("a batch joins each narrated change with '; ', in order")
    func batchJoinsWithSemicolon() {
        let before = Self.node(label: "Box")
        var moved = before
        moved.frame.origin = BoardPoint(x: 50, y: 0)
        let added = Self.node(id: "n2", label: "Fresh")

        let sentence = DeltaNarrator.narrateBatch([
            (before: before, after: moved),
            (before: nil, after: added),
        ])
        #expect(sentence == "user moved the Box node; user added a node named Fresh")
    }

    @Test("a batch drops any change that narrates to nothing (e.g. model-authored) rather than leaving a gap")
    func batchDropsNilEntries() {
        let before = Self.node(label: "Box")
        var moved = before
        moved.frame.origin = BoardPoint(x: 50, y: 0)

        let modelBefore = Self.node(id: "m1", author: .model)
        var modelAfter = modelBefore
        modelAfter.frame.origin = BoardPoint(x: 5, y: 5)

        let sentence = DeltaNarrator.narrateBatch([
            (before: modelBefore, after: modelAfter),
            (before: before, after: moved),
        ])
        #expect(sentence == "user moved the Box node")
    }

    @Test("an empty batch narrates to nothing")
    func emptyBatchNarratesNothing() {
        #expect(DeltaNarrator.narrateBatch([]) == nil)
    }
}
