import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase

/// The voice agent reads the board's working memory on every turn.
@Suite("VoiceContext — the board's working memory")
struct VoiceContextWorkingMemoryTests {

    private static let boardID = UUID(uuidString: "6F9A1C2E-0000-4000-8000-000000000150")!

    private static let canvasBlock = "- n1: Upload retries"
    private static let inFlightBlock = "send_to_session (Claude), running 12s: which files call ProcessRunner?"

    private func store() throws -> FactStore {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        try store.save(VoiceContextTests.document(summaries: [
            VoiceContextTests.summary("sent the retry fix to the session", at: "2026-09-14T10:00:00Z"),
        ]))
        return store
    }

    private static func memory(disk: String = "Canvas is a macOS app for talking to coding sessions.",
                               cache: [WorkingMemory.CacheEntry] = [
                                   WorkingMemory.CacheEntry(
                                       id: "c1", text: "UploadRetry backs off 2s, 4s, 8s.",
                                       source: "lookup", writtenAt: Date(timeIntervalSince1970: 1_700_000_000)),
                               ]) -> WorkingMemory {
        WorkingMemory(boardID: boardID, repoPath: "/tmp/repo", version: 0, disk: disk, cache: cache,
                      updatedAt: Date(timeIntervalSince1970: 1_700_000_100),
                      producedByJob: "job-1", transcriptOffsets: [:])
    }

    private func assemble(_ context: VoiceContext, boardID: UUID?) throws -> VoiceContext.Assembled {
        try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                             inFlight: Self.inFlightBlock, canvas: Self.canvasBlock, boardID: boardID)
    }

    private static func stableHalf(_ assembled: VoiceContext.Assembled) -> String {
        String(assembled.prompt.prefix(assembled.cacheablePrefixLength))
    }

    private static func volatileHalf(_ assembled: VoiceContext.Assembled) -> String {
        String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
    }

    // MARK: - Nothing changes without a memory

    @Test("no board id: the prompt is byte-identical to the call without the parameter")
    func noBoardIsUnchanged() throws {
        let store = try store()
        try store.save(Self.memory(), expectedVersion: 0)
        let context = VoiceContext(store: store)
        let today = try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                         inFlight: Self.inFlightBlock, canvas: Self.canvasBlock)
        let nilBoard = try assemble(context, boardID: nil)

        #expect(nilBoard == today)
        #expect(nilBoard.prompt.contains("# RECENT WORK\n- [2026-09-14T10:00:00Z]"),
                "the fact store's summaries are still there")
        #expect(nilBoard.memoryVersion == nil)
        #expect(nilBoard.memoryCharacters == 0)
    }

    @Test("a board with no memory file: the prompt is byte-identical to the call without a board")
    func boardWithoutMemoryIsUnchanged() throws {
        let context = VoiceContext(store: try store())
        let today = try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                         inFlight: Self.inFlightBlock, canvas: Self.canvasBlock)
        let withBoard = try assemble(context, boardID: Self.boardID)

        #expect(withBoard == today)
        #expect(withBoard.memoryVersion == nil)
    }

    @Test("VOI-220: the user's keywords reach the voice model's prompt, first in the keyword line")
    func userKeywordsReachThePrompt() throws {
        let store = try store()
        try store.save(Self.memory(), expectedVersion: 0)
        let assembled = try VoiceContext(store: store).assemble(
            sessionID: "s1", boardID: Self.boardID, userKeywords: ["Zorblax"])
        #expect(Self.stableHalf(assembled).contains("Project recognition keywords: Zorblax, UploadRetry"))

        // With no memory the block still carries them.
        let bare = try VoiceContext(store: store).assemble(sessionID: "s1", userKeywords: ["Zorblax"])
        #expect(Self.stableHalf(bare).contains("Project recognition keywords: Zorblax"))
    }

    // MARK: - With a memory

    @Test("the memory is in the stable half, under its instruction line, and the boundary covers it")
    func memoryIsInTheStableHalf() throws {
        let store = try store()
        let saved = try store.save(Self.memory(), expectedVersion: 0)
        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)

        let stable = Self.stableHalf(assembled)
        // The voice prompt uses the voice render.
        let rendered = saved.renderCappedForVoice().text
        // The memory sits above the conversation summary, which is now the last thing in the cached prefix.
        #expect(stable.contains(VoiceContext.workingMemoryPreface
                                + VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: saved.transcriptionKeywords)
                                + rendered))
        #expect(stable.hasSuffix("we were fixing upload retries\n\n"))
        #expect(assembled.cacheablePrefixLength >= stable.count)
        #expect(!Self.volatileHalf(assembled).contains("UploadRetry backs off"))
        #expect(VoiceContext.workingMemoryPreface.contains("Do not invent facts."))
        #expect(assembled.hasFacts)
        #expect(assembled.memoryVersion == 1)
        #expect(assembled.memoryCharacters == rendered.count)
        #expect(assembled.droppedMemoryEntries == 0)
    }

    @Test("memory carries project recognition keywords without promoting them to facts")
    func memoryCarriesTranscriptionVocabulary() throws {
        let memory = Self.memory(disk: "Rendezvous is the perfume brand's landing page.")
        #expect(memory.transcriptionKeywords.contains("Rendezvous"))

        let store = try store()
        try store.save(memory, expectedVersion: 0)
        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)
        #expect(assembled.prompt.contains("# TRANSCRIPTION-SENSITIVE VOCABULARY"))
        #expect(assembled.prompt.contains("Project recognition keywords: Rendezvous"))
        #expect(assembled.prompt.contains("Do not turn a likely transcription\ninto a project fact"))
    }

    @Test("the stable half is preamble, current state, the memory, then the summary (VOI-175)")
    func stableHalfOrder() throws {
        let store = try store()
        let saved = try store.save(Self.memory(), expectedVersion: 0)
        let context = VoiceContext(store: store)
        let assembled = try assemble(context, boardID: Self.boardID)
        let today = try assemble(context, boardID: nil)

        // The summary is last in the stable half either way.
        let todayStable = Self.stableHalf(today)
        let metadata = FactStoreRenderer.metadata(try store.load(sessionID: "s1"))
        let summaryStart = try #require(
            todayStable.range(of: "The last conversation on this board ended")).lowerBound
        let head = String(todayStable[todayStable.startIndex..<summaryStart])
        let summary = String(todayStable[summaryStart...])
        #expect(head.hasSuffix(metadata))
        #expect(summary.hasSuffix("we were fixing upload retries\n\n"))

        let withoutMetadata = String(head.dropLast(metadata.count))
        #expect(Self.stableHalf(assembled)
                == withoutMetadata + VoiceContext.workingMemoryPreface
                + VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: saved.transcriptionKeywords)
                + saved.renderCappedForVoice().text + summary)
    }

    @Test("the fact store's metadata and summaries are not emitted when a memory is used")
    func factStoreBlocksAbsent() throws {
        let store = try store()
        try store.save(Self.memory(), expectedVersion: 0)
        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)

        #expect(!assembled.prompt.contains("A macOS menu-bar app for talking to running coding sessions"),
                "the metadata's intent line")
        #expect(!assembled.prompt.contains("inv-01"), "the metadata's invariant")
        #expect(!assembled.prompt.contains("sent the retry fix to the session"), "the summary")
    }

    @Test("the volatile half is today's, less the fact store's summaries")
    func volatileHalfUnchanged() throws {
        let store = try store()
        try store.save(Self.memory(), expectedVersion: 0)
        let context = VoiceContext(store: store)
        let assembled = try assemble(context, boardID: Self.boardID)
        let today = try assemble(context, boardID: nil)

        let summaries = FactStoreRenderer.summaries(try store.load(sessionID: "s1"))
        let todayVolatile = Self.volatileHalf(today)
        #expect(todayVolatile.hasPrefix(summaries))
        #expect(Self.volatileHalf(assembled) == String(todayVolatile.dropFirst(summaries.count)))
        #expect(Self.volatileHalf(assembled).contains(Self.inFlightBlock))
    }

    @Test("an empty-cache memory still counts as a memory")
    func diskOnlyMemory() throws {
        let store = try store()
        try store.save(Self.memory(cache: []), expectedVersion: 0)
        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)
        #expect(assembled.hasFacts)
        #expect(Self.stableHalf(assembled).contains("# PROJECT\nCanvas is a macOS app for talking to coding sessions.\n"))
    }

    @Test("entries the voice render drops are counted on the assembled context")
    func droppedEntriesSurface() throws {
        let store = try store()
        let big = String(repeating: "x", count: WorkingMemory.maxVoiceCharacters / 2)
        let cache = (1...3).map {
            WorkingMemory.CacheEntry(id: "c\($0)", text: big, source: "lookup",
                                     writtenAt: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let saved = try store.save(Self.memory(cache: cache), expectedVersion: 0)
        let capped = saved.renderCappedForVoice()
        #expect(capped.droppedEntries > 0, "the fixture has to overflow the cap")

        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)
        #expect(assembled.droppedMemoryEntries == capped.droppedEntries)
        #expect(assembled.memoryCharacters == capped.text.count)
    }

    /// `VoiceContextInFlightTests.theStableHalfDoesNotMove`'s property, for the memory: the prefix stays put
    /// across turns while the memory is unchanged, and moves on the turn after a save.
    @Test("the stable half does not move across turns, and moves after a save")
    func stableHalfMovesOnlyOnSave() throws {
        let store = try store()
        let first = try store.save(Self.memory(), expectedVersion: 0)
        let context = VoiceContext(store: store)

        let turn1 = try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                         boardID: Self.boardID)
        let turn2 = try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                         inFlight: Self.inFlightBlock, canvas: Self.canvasBlock,
                                         boardID: Self.boardID)
        #expect(turn1.cacheablePrefixLength == turn2.cacheablePrefixLength)
        #expect(Self.stableHalf(turn1) == Self.stableHalf(turn2))

        var next = first
        next.disk = "Canvas is a macOS app. The voice agent reads a per-board memory."
        try store.save(next, expectedVersion: first.version)

        let turn3 = try context.assemble(sessionID: "s1", conversationSummary: "we were fixing upload retries",
                                         inFlight: Self.inFlightBlock, canvas: Self.canvasBlock,
                                         boardID: Self.boardID)
        #expect(Self.stableHalf(turn3) != Self.stableHalf(turn2))
        #expect(Self.stableHalf(turn3).contains("reads a per-board memory"))
        #expect(turn3.memoryVersion == 2)
        #expect(Self.volatileHalf(turn3) == Self.volatileHalf(turn2))
    }

    // MARK: - The request

    @Test("on the Anthropic route the memory is inside the cache_control system block")
    func memoryInsideAnthropicCacheBlock() throws {
        let store = try store()
        try store.save(Self.memory(), expectedVersion: 0)
        let assembled = try assemble(VoiceContext(store: store), boardID: Self.boardID)

        let request = try VoiceRequest.build(
            credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
            context: assembled, utterance: "how do retries back off?"
        )
        let system = try #require(try VoiceRequestTests.body(request)["system"] as? [[String: Any]])
        let cached = system.filter { $0["cache_control"] != nil }
        #expect(cached.count == 1)
        let cachedText = try #require(cached.first?["text"] as? String)
        #expect(cachedText.contains("UploadRetry backs off 2s, 4s, 8s."))
        #expect(cachedText.contains(VoiceContext.workingMemoryPreface))
        let uncached = system.filter { $0["cache_control"] == nil }.compactMap { $0["text"] as? String }
        #expect(!uncached.contains { $0.contains("UploadRetry backs off") })
    }

    // MARK: - The order of the prompt

    @Test("the prompt reads preamble, repository state, cache in id order, disk, summary, then volatile")
    func promptOrder() throws {
        let store = FactStore(directory: VoiceContextTests.tempDirectory())
        let saved = try store.save(Self.memory(
            disk: "DISK-MARKER Canvas is a macOS app.",
            cache: [
                WorkingMemory.CacheEntry(id: "b-second", text: "CACHE-SECOND", source: "painter",
                                         writtenAt: Date(timeIntervalSince1970: 1)),
                WorkingMemory.CacheEntry(id: "a-first", text: "CACHE-FIRST", source: "dispatch",
                                         writtenAt: Date(timeIntervalSince1970: 9_000)),
            ]), expectedVersion: 0)
        let context = VoiceContext(store: store)

        let assembled = try context.assemble(
            sessionID: "s1", conversationSummary: "SUMMARY-MARKER we were fixing upload retries",
            currentState: CurrentState(branch: "REPO-STATE-MARKER"),
            inFlight: Self.inFlightBlock, canvas: Self.canvasBlock, boardID: Self.boardID)

        let prompt = assembled.prompt
        // The memory's words are listed as recognition keywords in the vocabulary block above the memory; the
        // sections are read after it.
        let vocabulary = VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: saved.transcriptionKeywords)
        let memoryStart = prompt.range(of: VoiceContext.workingMemoryPreface + vocabulary)?.upperBound
            ?? prompt.startIndex
        func at(_ needle: String) -> Int {
            let from = ["REPO-STATE-MARKER"].contains(needle) ? prompt.startIndex : memoryStart
            guard let range = prompt.range(of: needle, range: from..<prompt.endIndex) else {
                Issue.record("the prompt does not contain \(needle)")
                return Int.max
            }
            return prompt.distance(from: prompt.startIndex, to: range.lowerBound)
        }

        #expect(at("REPO-STATE-MARKER") > 0, "the instructions come first")
        // The voice render puts recent work before the project.
        let order = ["REPO-STATE-MARKER", "CACHE-FIRST", "CACHE-SECOND", "DISK-MARKER", "SUMMARY-MARKER",
                     Self.canvasBlock, Self.inFlightBlock].map(at)
        #expect(order == order.sorted(), "the sections are in the order VOI-175 fixed")

        // The boundary sits after the summary and before anything volatile.
        #expect(at("SUMMARY-MARKER") < assembled.cacheablePrefixLength)
        #expect(at(Self.canvasBlock) >= assembled.cacheablePrefixLength)
        // Written newest first, rendered by id: the cache order is the ids'.
        #expect(at("CACHE-FIRST") < at("CACHE-SECOND"))
        #expect(assembled.summaryText == "SUMMARY-MARKER we were fixing upload retries")
    }

}
