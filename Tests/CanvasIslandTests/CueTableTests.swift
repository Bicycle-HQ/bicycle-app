import CoreGraphics
import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase

// VOI-229 S2 (spec docs/spec-cue-markers-2026-10-03.md §3, §7 tests 23–24):
// the ids the voice model may point at, built from the island's document.
@Suite("CueTable")
struct CueTableTests {

    static let document = """
    root = Card([title, outline, hop2Asked])
    title = TextContent("Why the paste guard drops image turns and what to do about it now", "large")
    outline = Card([f1, f2, invoke])
    f1 = Callout("info", "The guard drops image turns", "Body text.")
    f2 = Callout("warning", "Retry has no cap", "More.")
    invoke = TextContent("A block named like a tool tag")
    orphan = TextContent("Nobody names me")
    hop2Asked = Accordion([hop2AskedItem])
    hop2AskedItem = AccordionItem("hop2AskedItem", "Why?", [hop2AskedAnswer])
    hop2AskedAnswer = Callout("info", "The overlap", "Two shifts overlap.")
    SPOKEN: The guard drops image turns.
    """

    @Test("23: root, anchor, patches, then reading order; unreferenced, …Asked and tool-tag ids skipped")
    func order() {
        let table = CueTable.island("answer-1", document: Self.document, anchorBlockID: "f2", patches: ["f1"])
        #expect(table.rows.map(\.key) == ["root", "f2", "f1", "title", "outline"])
        #expect(table.rows.first?.address == Address(surface: "answer-1"))
        #expect(table.rows.dropFirst().allSatisfy { $0.address == Address(surface: "answer-1", part: $0.key) })
        #expect(table.address(for: "f1") == Address(surface: "answer-1", part: "f1"))
        #expect(table.address(for: "orphan") == nil)
        #expect(table.address(for: "invoke") == nil, "a key equal to a tool tag name is never offered")
    }

    @Test("23: without an anchor or patches, reading order from root")
    func readingOrderOnly() {
        let table = CueTable.island("answer-1", document: Self.document)
        #expect(table.rows.map(\.key) == ["root", "title", "outline", "f1", "f2"])
    }

    @Test("23: at most twelve rows")
    func cap() {
        let ids = (1...20).map { "s\($0)" }
        let document = "root = Card([\(ids.joined(separator: ", "))])\n"
            + ids.map { "\($0) = TextContent(\"Block \($0)\")" }.joined(separator: "\n")
        let table = CueTable.island("answer-2", document: document)
        #expect(table.rows.count == 12)
        #expect(table.rows.map(\.key) == ["root"] + ids.prefix(11))
    }

    @Test("24: label is the callee and its first literal, cut at 40 characters on a word boundary")
    func labels() {
        let table = CueTable.island("answer-1", document: Self.document)
        let labels = Dictionary(uniqueKeysWithValues: table.rows.map { ($0.key, $0.label) })
        #expect(labels["root"] == "the whole island")
        #expect(labels["title"] == "TextContent \"Why the paste guard drops image turns\"")
        #expect(labels["outline"] == "Card")
        #expect(labels["f1"] == "Callout \"The guard drops image turns\"")
    }

    @Test("the prompt block: the rules, then one row per id")
    func promptBlock() {
        let table = CueTable.island("answer-1", document: Self.document, anchorBlockID: nil, patches: [])
        #expect(table.promptBlock == """
        Blocks on the island in view. The island lights up a block while you talk about it only when you mark \
        it: whenever a sentence talks about one of these blocks, write ⟨hl:id⟩ right before the words that name \
        it. Mark each block you talk about, at most one marker per sentence. Only use ids from this list. The \
        markers are not spoken.
        Example: "⟨hl:title⟩Why the paste guard drops image turns is the part to look at first."
        - root: the whole island
        - title: TextContent "Why the paste guard drops image turns"
        - outline: Card
        - f1: Callout "The guard drops image turns"
        - f2: Callout "Retry has no cap"
        """)
    }

    @Test("an empty document gives no table")
    func emptyDocument() {
        #expect(CueTable.island("answer-1", document: "  \n").rows.isEmpty)
    }

    @Test("readingOrder walks from root, then the statements nothing reaches")
    func readingOrderWalk() {
        #expect(OpenUILang.readingOrder(Self.document) == [
            "root", "title", "outline", "f1", "f2", "invoke", "hop2Asked", "hop2AskedItem", "hop2AskedAnswer",
            "orphan",
        ])
    }

    // MARK: - The mirror (read off the main actor)

    static func island(_ id: String, text: String?) -> CanvasObject {
        CanvasObject(id: id, kind: .island, frame: BoardRect(x: 0, y: 0, width: 100, height: 100), author: .model,
                     island: CanvasObject.IslandPayload(minimized: false, islandType: "openui",
                                                        document: text.map { IslandDocument(text: $0, source: .activity(runID: UUID())) }))
    }

    @Test("the mirror picks the anchor island, then the island in view, and carries its patches")
    func mirrorPicksIsland() {
        let mirror = BoardContextMirror()
        mirror.update(objects: [Self.island("answer-1", text: Self.document),
                                Self.island("answer-2", text: "root = Card([a])\na = TextContent(\"A\")"),
                                Self.island("blank", text: nil)], appended: nil)
        #expect(mirror.cueTable(anchor: nil) == nil, "nothing in view, no anchor")

        mirror.islandInViewChanged("answer-1")
        mirror.amended("answer-1", changed: ["f2"])
        #expect(mirror.cueTable(anchor: nil)?.rows.map(\.key) == ["root", "f2", "title", "outline", "f1"])

        let anchored = mirror.cueTable(anchor: TurnAnchor(islandID: "answer-2", blockID: "a"))
        #expect(anchored?.rows.map(\.key) == ["root", "a"])

        let blankAnchor = mirror.cueTable(anchor: TurnAnchor(islandID: "blank", blockID: "x"))
        #expect(blankAnchor?.rows.first?.address.surface == "answer-1", "an island with no document is skipped")

        mirror.islandInViewChanged(nil)
        #expect(mirror.cueTable(anchor: nil) == nil)
    }
}

// VOI-229 S2 fix round: an amendment's patches belong to the board as it was;
// a reopened board, or an island that is gone, carries none.
extension CueTableTests {

    @Test("the mirror forgets patches on reset and when their island is removed")
    func mirrorForgetsPatches() {
        let mirror = BoardContextMirror()
        let objects = [Self.island("answer-1", text: Self.document)]
        mirror.update(objects: objects, appended: nil)
        mirror.islandInViewChanged("answer-1")
        mirror.amended("answer-1", changed: ["f2"])
        #expect(mirror.cueTable(anchor: nil)?.rows.map(\.key) == ["root", "f2", "title", "outline", "f1"])

        mirror.reset(objects: objects, journal: [])
        #expect(mirror.cueTable(anchor: nil)?.rows.map(\.key) == ["root", "title", "outline", "f1", "f2"],
                "reset drops the patches and keeps the island in view")

        mirror.amended("answer-1", changed: ["f2"])
        mirror.update(objects: [], appended: nil)
        mirror.update(objects: objects, appended: nil)
        #expect(mirror.cueTable(anchor: nil)?.rows.map(\.key) == ["root", "title", "outline", "f1", "f2"],
                "a removed island's patches do not come back with it")
    }
}
