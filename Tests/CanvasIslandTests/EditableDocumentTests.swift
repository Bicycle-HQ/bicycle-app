import Foundation
import Testing
@testable import Base

@Suite("Editable document model")
struct EditableDocumentTests {
    static let doc = EditableDocument(kindID: "brief", title: "Offline sync", blocks: [
        EditableBlock(id: "b-h1", kind: .heading, markdown: "## Task"),
        EditableBlock(id: "b-p1", kind: .paragraph, markdown: "Let a board work offline."),
        EditableBlock(id: "b-h2", kind: .heading, markdown: "## Done when"),
        EditableBlock(id: "b-p2", kind: .paragraph, markdown: "A board edited offline shows the same content after reconnect."),
    ])

    @Test("markdown joins blocks with one blank line")
    func markdown() {
        #expect(Self.doc.markdown == "## Task\n\nLet a board work offline.\n\n## Done when\n\nA board edited offline shows the same content after reconnect.")
    }

    @Test("part options are body blocks labelled by their section, cut to eight words")
    func partOptions() {
        #expect(Self.doc.partOptions == [
            JevAnswers.Option(key: "b-p1", label: "Task: Let a board work offline."),
            JevAnswers.Option(key: "b-p2", label: "Done when: A board edited offline shows the same content…"),
        ])
    }

    @Test("split keeps the first id and mints new ones for the rest")
    func split() {
        let blocks = EditableBlock.split("- one\n- two\n\nAnd a note.", keeping: "b-p1")
        #expect(blocks.count == 2)
        #expect(blocks[0] == EditableBlock(id: "b-p1", kind: .list, markdown: "- one\n- two"))
        #expect(blocks[1].kind == .paragraph && blocks[1].id != "b-p1" && blocks[1].id.hasPrefix("b-"))
    }

    @Test("changedSinceSent is true only when the content differs from what was sent")
    func changedSinceSent() {
        var doc = Self.doc
        #expect(doc.changedSinceSent == false)
        doc.sent = SentRecord(version: 1, markdown: doc.markdown, taskID: UUID())
        #expect(doc.changedSinceSent == false)
        doc.version = 2
        #expect(doc.changedSinceSent == false)
        doc.blocks[1].markdown = "Let a board work offline, and sync on reconnect."
        #expect(doc.changedSinceSent == true)
    }

    @Test("an island object with an editable document round-trips through the CanvasObject JSON the journal stores")
    func codable() throws {
        let payload = CanvasObject.IslandPayload(minimized: false, islandType: "document", editable: Self.doc)
        let object = CanvasObject(id: "doc-1", kind: .island, frame: .init(x: 0, y: 0, width: 560, height: 480),
                                  label: "Offline sync", author: .model, island: payload)
        let data = try JSONEncoder().encode(object)
        #expect(try JSONDecoder().decode(CanvasObject.self, from: data).island?.editable == Self.doc)
    }

    @Test("the document catalog entry is a web island with document persistence")
    func catalog() {
        let entry = NativeIslandCatalog.entry(for: "document")
        #expect(entry.web?.bundleName == "DocumentIsland")
        #expect(entry.web?.persistence == .document)
        #expect(entry.mintedByDefault == false)
    }
}
