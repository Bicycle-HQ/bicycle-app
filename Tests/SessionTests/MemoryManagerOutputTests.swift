import Foundation
import Testing
@testable import Work

/// `MemoryManagerOutput.parse` (VOI-148): the manager's tagged answer becomes a
/// disk and cache entries, or fails whole.
struct MemoryManagerOutputTests {

    static let full = """
    <disk>
    A voice app. Three parts: capture, model, speech.
    Now: working memory.
    </disk>
    <entry id="tts-runway" source="lookup 1a2b">
    The runway is six frames, 480 ms.
    </entry>
    <entry id="dispatch-7" source="dispatch 7">
    Two tests were added.
    </entry>
    <reasons>
    Added the runway answer.
    </reasons>
    """

    @Test("a full answer parses, keeping ids, sources and order, trimmed")
    func fullParses() throws {
        let output = try MemoryManagerOutput.parse(Self.full).get()
        #expect(output.disk == "A voice app. Three parts: capture, model, speech.\nNow: working memory.")
        #expect(output.entries == [
            .init(id: "tts-runway", source: "lookup 1a2b", text: "The runway is six frames, 480 ms."),
            .init(id: "dispatch-7", source: "dispatch 7", text: "Two tests were added."),
        ])
        #expect(output.reasons == "Added the runway answer.")
    }

    @Test("an answer with no entries and no reasons parses to a disk alone")
    func diskOnly() throws {
        let output = try MemoryManagerOutput.parse("<disk>Only the picture.</disk>").get()
        #expect(output.disk == "Only the picture.")
        #expect(output.entries.isEmpty)
        #expect(output.removals.isEmpty)
        #expect(output.reasons == "")
    }

    @Test("text around the tags is ignored")
    func surroundingText() throws {
        let output = try MemoryManagerOutput.parse("Here it is:\n<disk>D</disk>\nDone.").get()
        #expect(output.disk == "D")
    }

    @Test("an answer with no <disk> parses with no disk, meaning unchanged (VOI-175)")
    func absentDiskMeansUnchanged() throws {
        let output = try MemoryManagerOutput.parse("<entry id=\"a\" source=\"b\">x</entry>").get()
        #expect(output.disk == nil)
        #expect(output.entries == [.init(id: "a", source: "b", text: "x")])

        // An answer with nothing in it says nothing, and is a failure.
        #expect(MemoryManagerOutput.parse("") == .failure(.emptyAnswer))
        #expect(MemoryManagerOutput.parse("I have nothing to add.") == .failure(.emptyAnswer))
    }

    @Test("<remove id=\"…\"/> parses into removals, in order, beside upserts (VOI-175)")
    func removalsParse() throws {
        let text = """
        <disk>D</disk>
        <remove id="stale-one"/>
        <entry id="fresh" source="manager">New.</entry>
        <remove id="stale-two" />
        <reasons>Tidied.</reasons>
        """
        let output = try MemoryManagerOutput.parse(text).get()
        #expect(output.disk == "D")
        #expect(output.removals == ["stale-one", "stale-two"])
        #expect(output.entries == [.init(id: "fresh", source: "manager", text: "New.")])
        #expect(output.reasons == "Tidied.")
    }

    @Test("a removal with no id fails, and one cut off in its tag fails")
    func malformedRemoval() {
        guard case .failure(.malformedEntry) = MemoryManagerOutput.parse("<disk>D</disk><remove/>") else {
            Issue.record("expected malformedEntry")
            return
        }
        #expect(MemoryManagerOutput.parse("<disk>D</disk>\n<remove id=\"a") == .failure(.unclosedTag("remove")))
    }

    @Test("an unclosed disk fails")
    func unclosedDisk() {
        #expect(MemoryManagerOutput.parse("<disk>A voice app. Three parts") == .failure(.unclosedTag("disk")))
    }

    @Test("an empty disk fails")
    func emptyDisk() {
        #expect(MemoryManagerOutput.parse("<disk>\n  \n</disk>") == .failure(.emptyDisk))
    }

    @Test("a last entry cut off mid-text fails the whole answer")
    func truncatedLastEntry() {
        let cut = "<disk>D</disk>\n<entry id=\"a\" source=\"s\">one</entry>\n<entry id=\"b\" source=\"s\">tw"
        #expect(MemoryManagerOutput.parse(cut) == .failure(.unclosedTag("entry")))
    }

    @Test("an entry cut off inside its opening tag fails")
    func truncatedOpeningTag() {
        #expect(MemoryManagerOutput.parse("<disk>D</disk>\n<entry id=\"a\" sou") == .failure(.unclosedTag("entry")))
    }

    @Test("unclosed reasons fail")
    func unclosedReasons() {
        #expect(MemoryManagerOutput.parse("<disk>D</disk>\n<reasons>because") == .failure(.unclosedTag("reasons")))
    }

    @Test("an entry without an id fails")
    func entryWithoutID() {
        let text = "<disk>D</disk>\n<entry source=\"s\">one</entry>"
        guard case .failure(.malformedEntry) = MemoryManagerOutput.parse(text) else {
            Issue.record("expected malformedEntry")
            return
        }
    }

    @Test("an entry without a source keeps an empty source")
    func entryWithoutSource() throws {
        let output = try MemoryManagerOutput.parse("<disk>D</disk><entry id=\"a\">one</entry>").get()
        #expect(output.entries == [.init(id: "a", source: "", text: "one")])
    }
}
