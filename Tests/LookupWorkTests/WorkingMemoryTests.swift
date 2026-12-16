import Foundation
import Testing
@testable import KnowledgeBase

/// `WorkingMemory` is the board's working memory document (VOI-146): a disk
/// that holds the big picture and a cache of what recent background jobs
/// found. These cases pin the three things later phases rely on: the value
/// survives JSON unchanged, `render()` is byte-stable and ordered, and
/// `renderCapped()` only ever drops whole cache entries from the end and
/// never shortens the disk.
struct WorkingMemoryTests {

    private static let boardID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!

    private static func entry(_ id: String, _ text: String, source: String = "lookup") -> WorkingMemory.CacheEntry {
        WorkingMemory.CacheEntry(
            id: id,
            text: text,
            source: source,
            writtenAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
    }

    private static func memory(disk: String, cache: [WorkingMemory.CacheEntry]) -> WorkingMemory {
        WorkingMemory(
            boardID: boardID,
            repoPath: "/repo",
            version: 3,
            disk: disk,
            cache: cache,
            updatedAt: Date(timeIntervalSince1970: 1_700_000_500),
            producedByJob: "job-7",
            transcriptOffsets: ["session-a": 1_024]
        )
    }

    @Test("the constants are the plan's")
    func constants() {
        #expect(WorkingMemory.maxTokens == 50_000)
        #expect(WorkingMemory.maxRenderedCharacters == 200_000)
    }

    @Test("a memory survives a JSON round trip unchanged")
    func codableRoundTrip() throws {
        let original = Self.memory(
            disk: "Canvas is a macOS app.\nIt has a voice pipeline.",
            cache: [Self.entry("a", "first"), Self.entry("b", "second", source: "dispatch")]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(original)
        let decoded = try JSONDecoder().decode(WorkingMemory.self, from: data)
        #expect(decoded == original)
        #expect(try encoder.encode(decoded) == data)
    }

    @Test("a memory file written before recordedJobIDs existed decodes with none recorded")
    func oldJSONDecodesWithoutRecordedJobIDs() throws {
        let encoder = JSONEncoder()
        var object = try #require(try JSONSerialization.jsonObject(
            with: encoder.encode(Self.memory(disk: "Old.", cache: []))) as? [String: Any])
        object.removeValue(forKey: "recordedJobIDs")
        let data = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WorkingMemory.self, from: data)
        #expect(decoded.recordedJobIDs == [])
        #expect(decoded.disk == "Old.")
    }

    @Test("recording job ids keeps the newest 200, newest last")
    func recordedJobIDsCapKeepsNewest() {
        var memory = Self.memory(disk: "D", cache: [])
        memory.recordJobIDs((0..<150).map { "job-\($0)" })
        memory.recordJobIDs((150..<260).map { "job-\($0)" })
        #expect(WorkingMemory.maxRecordedJobIDs == 200)
        #expect(memory.recordedJobIDs.count == 200)
        #expect(memory.recordedJobIDs.first == "job-60")
        #expect(memory.recordedJobIDs.last == "job-259")
    }

    @Test("render puts the disk under PROJECT, then each cache entry in order with its source")
    func renderIsOrdered() {
        let memory = Self.memory(
            disk: "The big picture.",
            cache: [Self.entry("one", "First finding.", source: "lookup"),
                    Self.entry("two", "Second finding.", source: "dispatch")]
        )
        let expected = """
        # PROJECT
        The big picture.

        # RECENT WORK

        ## [one] source: lookup
        First finding.

        ## [two] source: dispatch
        Second finding.

        """
        #expect(memory.render() == expected)
    }

    @Test("render with an empty cache is the disk section alone")
    func renderWithoutCache() {
        let memory = Self.memory(disk: "Only the disk.", cache: [])
        #expect(memory.render() == "# PROJECT\nOnly the disk.\n")
    }

    @Test("render is byte-stable for equal input")
    func renderIsByteStable() {
        let a = Self.memory(disk: "Disk ✓ é", cache: [Self.entry("x", "text"), Self.entry("y", "more")])
        let b = Self.memory(disk: "Disk ✓ é", cache: [Self.entry("x", "text"), Self.entry("y", "more")])
        #expect(Data(a.render().utf8) == Data(b.render().utf8))
        #expect(Data(a.render().utf8) == Data(a.render().utf8))
        #expect(a.renderCapped().text == a.render())
        #expect(a.renderCapped().droppedEntries == 0)
    }

    @Test("renderCapped drops whole entries from the end until the text fits")
    func renderCappedDropsTrailingEntries() {
        let big = String(repeating: "c", count: 60_000)
        let cache = (0..<5).map { Self.entry("e\($0)", big) }
        let memory = Self.memory(disk: "Short disk.", cache: cache)
        #expect(memory.render().count > WorkingMemory.maxRenderedCharacters)

        let capped = memory.renderCapped()
        #expect(capped.text.count <= WorkingMemory.maxRenderedCharacters)
        // Three 60,000-character entries fit in 200,000; a fourth does not.
        #expect(capped.droppedEntries == 2)

        var kept = memory
        kept.cache = Array(cache.prefix(3))
        #expect(capped.text == kept.render())
    }

    @Test("renderCapped never shortens the disk, even when the disk alone is over the cap")
    func renderCappedNeverCutsDisk() {
        let disk = String(repeating: "d", count: WorkingMemory.maxRenderedCharacters + 10)
        let memory = Self.memory(disk: disk, cache: [Self.entry("a", "one"), Self.entry("b", "two")])

        let capped = memory.renderCapped()
        #expect(capped.droppedEntries == 2)
        #expect(capped.text == "# PROJECT\n\(disk)\n")
        #expect(capped.text.contains(disk))
    }

    @Test("render orders cache entries by id, whatever order they are stored in (VOI-175)")
    func renderOrdersByID() {
        let memory = Self.memory(
            disk: "The big picture.",
            cache: [Self.entry("zebra", "Last.", source: "painter"),
                    Self.entry("alpha", "First.", source: "dispatch"),
                    Self.entry("middle", "Between.", source: "manager")]
        )
        let expected = """
        # PROJECT
        The big picture.

        # RECENT WORK

        ## [alpha] source: dispatch
        First.

        ## [middle] source: manager
        Between.

        ## [zebra] source: painter
        Last.

        """
        #expect(memory.render() == expected)

        // An upsert appends at its own place in id order rather than reshuffling
        // the entries before it, so the cached prefix survives.
        var reordered = memory
        reordered.cache = [memory.cache[1], memory.cache[2], memory.cache[0]]
        #expect(reordered.render() == expected)
        #expect(reordered.renderCapped().text == expected)
    }
}
