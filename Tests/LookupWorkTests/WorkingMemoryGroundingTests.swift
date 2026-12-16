import Foundation
import Testing
@testable import KnowledgeBase

/// VOI-230 E1, grounding. On 3 Oct a finished agent's answer was the entry
/// the cap dropped, older notes survived, and the voice then invented about
/// thirty file paths. A capped render drops other notes first, oldest first,
/// and never drops every finished agent answer.
struct WorkingMemoryGroundingTests {

    private static let boardID = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
    private static let base = Date(timeIntervalSince1970: 1_759_500_000)

    private static func memory(disk: String = "Short disk.", cache: [WorkingMemory.CacheEntry]) -> WorkingMemory {
        WorkingMemory(boardID: boardID, repoPath: "/repo", version: 1, disk: disk, cache: cache,
                      updatedAt: base, producedByJob: nil, transcriptOffsets: [:])
    }

    /// A finished look-up, as `LookupCoordinator` writes it: the dispatch
    /// source and the durable brief. The id sorts after every note, which is
    /// what put it at the end of the drop order on 3 Oct.
    private static func answer(_ n: Int, chars: Int, minutes: Double) -> WorkingMemory.CacheEntry {
        let id = DispatchMemoryEntry.id(runID: UUID(uuidString: "FFFFFFFF-0000-0000-0000-00000000000\(n)")!)
        let text = "# DURABLE RESEARCH BRIEF\n## Answer\nANSWER-\(n) "
            + String(repeating: "Sources/CanvasCore/File\(n).swift ", count: chars / 34)
        return WorkingMemory.CacheEntry(id: id, text: text, source: DispatchMemoryEntry.source,
                                        writtenAt: base.addingTimeInterval(minutes * 60))
    }

    private static func note(_ n: Int, chars: Int, minutes: Double) -> WorkingMemory.CacheEntry {
        WorkingMemory.CacheEntry(id: String(format: "a-note-%02d", n), text: "NOTE-\(n) " + String(repeating: "n", count: chars),
                                 source: "manager", writtenAt: base.addingTimeInterval(minutes * 60))
    }

    /// The 3 Oct turn: two finished answers and many older notes, over the cap.
    private static func octoberThird(answerChars: Int, noteChars: Int, notes: Int) -> WorkingMemory {
        let olderNotes = (0..<notes).map { note($0, chars: noteChars, minutes: Double($0)) }
        return memory(cache: olderNotes + [answer(1, chars: answerChars, minutes: 100),
                                           answer(2, chars: answerChars, minutes: 110)])
    }

    @Test("kind: a finished dispatch answer is an agent answer; an in-flight line and other notes are not")
    func kindIsSetAtCreation() {
        let run = UUID()
        let inFlight = WorkingMemory.CacheEntry(
            id: DispatchMemoryEntry.id(runID: run),
            text: DispatchMemoryEntry.inFlight(brief: "find callers", sentAt: Self.base, runID: run),
            source: DispatchMemoryEntry.source, writtenAt: Self.base)
        #expect(inFlight.kind == .note)
        #expect(Self.answer(1, chars: 100, minutes: 0).kind == .agentAnswer)
        #expect(Self.note(1, chars: 10, minutes: 0).kind == .note)
        let explicit = WorkingMemory.CacheEntry(id: "x", text: "t", source: "manager", writtenAt: Self.base,
                                                kind: .agentAnswer)
        #expect(explicit.kind == .agentAnswer)
    }

    @Test("kind survives a JSON round trip, and a file written before it existed decodes it from the entry")
    func kindRoundTrips() throws {
        let memory = Self.memory(cache: [Self.answer(1, chars: 100, minutes: 0), Self.note(1, chars: 10, minutes: 0)])
        let data = try JSONEncoder().encode(memory)
        #expect(try JSONDecoder().decode(WorkingMemory.self, from: data) == memory)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var cache = try #require(object["cache"] as? [[String: Any]])
        for index in cache.indices { cache[index]["kind"] = nil }
        object["cache"] = cache
        let old = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(WorkingMemory.self, from: old)
        #expect(decoded.orderedCache.map(\.kind) == [.note, .agentAnswer])
    }

    @Test("3 Oct, voice: two agent answers and many older notes over the cap — both answers are rendered")
    func voiceKeepsBothAnswers() {
        let memory = Self.octoberThird(answerChars: 3_000, noteChars: 2_000, notes: 20)
        #expect(memory.render().count > WorkingMemory.maxVoiceCharacters)
        let (text, dropped) = memory.renderCappedForVoice()
        #expect(text.count <= WorkingMemory.maxVoiceCharacters)
        #expect(dropped > 0)
        #expect(text.contains("ANSWER-1"), "the older answer was dropped")
        #expect(text.contains("ANSWER-2"), "the newer answer was dropped")
        // Notes go oldest first: the newest note survives the oldest.
        #expect(!text.contains("NOTE-0 "))
        #expect(text.contains("NOTE-19 "))
    }

    @Test("3 Oct, full render: two agent answers and many older notes over the cap — both answers are rendered")
    func cappedKeepsBothAnswers() {
        let memory = Self.octoberThird(answerChars: 30_000, noteChars: 20_000, notes: 12)
        #expect(memory.render().count > WorkingMemory.maxRenderedCharacters)
        let (text, dropped) = memory.renderCapped()
        #expect(text.count <= WorkingMemory.maxRenderedCharacters)
        #expect(dropped > 0)
        #expect(text.contains("ANSWER-1"))
        #expect(text.contains("ANSWER-2"))
    }

    @Test("agent answers alone over the voice cap: the newest is kept, cut within, never all dropped")
    func answersAloneOverTheCapKeepTheNewest() {
        let memory = Self.memory(cache: [Self.answer(1, chars: 20_000, minutes: 0),
                                         Self.answer(2, chars: 20_000, minutes: 10),
                                         Self.answer(3, chars: 40_000, minutes: 20)])
        let (text, dropped) = memory.renderCappedForVoice()
        #expect(text.count <= WorkingMemory.maxVoiceCharacters)
        #expect(text.contains("ANSWER-3"), "the newest answer must survive, cut if it has to be")
        #expect(!text.contains("ANSWER-1"))
        #expect(dropped == 2)
        #expect(text.contains("# PROJECT\nShort disk."))
    }

    @Test("a full disk still leaves the newest agent answer a place in the voice render")
    func fullDiskLeavesRoomForTheNewestAnswer() {
        let disk = (0..<14).map { "Section \($0)\n" + String(repeating: "d", count: 2_400) }.joined(separator: "\n\n")
        let memory = Self.memory(disk: disk, cache: [Self.note(1, chars: 2_000, minutes: 0),
                                                     Self.answer(1, chars: 6_000, minutes: 5)])
        let (text, _) = memory.renderCappedForVoice()
        #expect(text.count <= WorkingMemory.maxVoiceCharacters)
        #expect(text.contains("ANSWER-1"))
        #expect(!text.contains("NOTE-1 "))
    }

    @Test("fix round 4: the disk gives up only what a small newest answer needs, and no note takes it")
    func diskCutOnlyForTheAnswer() {
        // Many short paragraphs, so a cut at a paragraph boundary is close to
        // the limit asked for.
        let disk = (0..<400).map { "P\($0) " + String(repeating: "d", count: 95) }.joined(separator: "\n\n")
        let small = Self.answer(1, chars: 300, minutes: 5)
        let memory = Self.memory(disk: disk, cache: [Self.note(1, chars: 1_500, minutes: 0), small])
        let (text, _) = memory.renderCappedForVoice()
        #expect(text.count <= WorkingMemory.maxVoiceCharacters)
        #expect(text.contains("ANSWER-1"))
        #expect(!text.contains("NOTE-1 "), "a note filled room taken from the project section")
        let project = text.components(separatedBy: "# PROJECT\n").last ?? ""
        // The whole minimum would leave the disk under this; the answer's own
        // size leaves it over.
        let wholeMinimum = WorkingMemory.maxVoiceDiskCharacters - WorkingMemory.minimumAnswerCharacters - 20
        #expect(project.count > wholeMinimum, "disk kept \(project.count)")
    }

    @Test("fix round 5: the in-flight prefix is the one DispatchMemoryEntry writes")
    func inFlightPrefixIsShared() {
        let line = DispatchMemoryEntry.inFlight(brief: "b", sentAt: Self.base, runID: UUID())
        #expect(line.hasPrefix(WorkingMemory.CacheEntry.Kind.inFlightPrefix))
        #expect(!WorkingMemory.CacheEntry.Kind.inFlightPrefix.isEmpty)
    }
}
