import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import KnowledgeBase
@testable import Work

// `WorkingMemoryPass` (VOI-148): the fact-store writer that runs the memory
// manager after every background job on a board. Driven with a stub transport
// and a temp-directory `FactStore`; nothing here touches the network.

/// A reply script and a record of every request, with an optional gate that
/// holds a call until the test opens it.
private final class StubTransport: @unchecked Sendable, ModelCalling {
    private let lock = NSLock()
    private var script: [Result<ModelReply, ModelCallFailure>]
    private var _requests: [URLRequest] = []
    private var gates: [String: CheckedContinuation<Void, Never>] = [:]
    private var gatedMarkers: Set<String> = []
    private var opened: Set<String> = []
    /// Runs inside a call, before it replies. Used to simulate another writer.
    var duringCall: (@Sendable (Int) -> Void)?

    init(_ script: [Result<ModelReply, ModelCallFailure>] = []) {
        self.script = script
    }

    static func ok(_ text: String = StubTransport.memoryText, stop: String = "end_turn")
        -> Result<ModelReply, ModelCallFailure> {
        .success(ModelReply(text: text, stopReason: stop, inputTokens: 1200, outputTokens: 340))
    }

    static let memoryText = """
    <disk>A voice app.</disk>
    <entry id="runway" source="lookup">Six frames, 480 ms.</entry>
    <entry id="tests" source="dispatch">Two tests added.</entry>
    <reasons>Added both.</reasons>
    """

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    var users: [String] {
        requests.map { request in
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let messages = body?["messages"] as? [[String: Any]] ?? []
            return messages.last?["content"] as? String ?? ""
        }
    }

    /// Holds every call whose user prompt contains `marker` until `open(marker)`.
    func gate(_ marker: String) {
        lock.lock(); gatedMarkers.insert(marker); lock.unlock()
    }

    func open(_ marker: String) {
        lock.lock()
        opened.insert(marker)
        let continuation = gates.removeValue(forKey: marker)
        lock.unlock()
        continuation?.resume()
    }

    private func begin(_ request: URLRequest, user: String) -> (number: Int, marker: String?) {
        lock.lock(); defer { lock.unlock() }
        _requests.append(request)
        let marker = gatedMarkers.first { user.contains($0) && !opened.contains($0) }
        return (_requests.count, marker)
    }

    private func park(_ marker: String, _ continuation: CheckedContinuation<Void, Never>) {
        lock.lock()
        if opened.contains(marker) {
            lock.unlock()
            continuation.resume()
        } else {
            gates[marker] = continuation
            lock.unlock()
        }
    }

    private func nextReply() -> Result<ModelReply, ModelCallFailure> {
        lock.lock(); defer { lock.unlock() }
        return script.isEmpty ? StubTransport.ok() : script.removeFirst()
    }

    func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        let request = call.request.urlRequest
        let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
        let user = ((body?["messages"] as? [[String: Any]])?.last?["content"] as? String) ?? ""
        let (number, marker) = begin(request, user: user)
        if let marker {
            await withCheckedContinuation { park(marker, $0) }
        }
        duringCall?(number)
        return nextReply()
    }
}

/// Records what reaches the old writer.
private final class FallbackWriter: FactStoreWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _jobs: [String] = []
    var jobs: [String] { lock.lock(); defer { lock.unlock() }; return _jobs }

    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        lock.lock(); _jobs.append(job.jobID); lock.unlock()
        completion(.skipped("fallback"))
    }
}

private final class Collector<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [T] = []
    var items: [T] { lock.lock(); defer { lock.unlock() }; return _items }
    func append(_ item: T) { lock.lock(); _items.append(item); lock.unlock() }

    func wait(for count: Int, seconds: TimeInterval = 10) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if items.count >= count { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return items.count >= count
    }
}

private final class StubLedger: ConversationLedger, @unchecked Sendable {
    func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {}
    func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
    func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        [ConversationMessage(role: .user, text: "what is the runway on \(scope.boardID?.uuidString ?? "none")?")]
    }
    func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { [] }
    func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? {
        ConversationSummary(text: "They talked about speech.", coversThroughEventID: 1)
    }
    func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
    func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }
}

@Suite("WorkingMemoryPass")
struct WorkingMemoryPassTests {

    static let board = UUID(uuidString: "00000000-0000-0000-0000-00000000B0A1")!
    static let otherBoard = UUID(uuidString: "00000000-0000-0000-0000-00000000B0A2")!

    private static func tempStore() -> FactStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("working-memory-pass-\(UUID().uuidString)", isDirectory: true)
        return FactStore(directory: dir)
    }

    static func job(_ id: String, board: UUID? = WorkingMemoryPassTests.board, session: String = "s1",
                    repoPath: String? = "/repo") -> BackgroundJobResult {
        BackgroundJobResult(boardID: board, jobID: id, brief: "brief for \(id)", sessionID: session,
                            repoPath: repoPath, finishedAt: Date(timeIntervalSince1970: 1_000),
                            content: .lookup(LookupAnswer(spoken: "answer \(id)", detail: "detail \(id)")))
    }

    private struct Rig {
        let pass: WorkingMemoryPass
        let store: FactStore
        let transport: StubTransport
        let fallback: FallbackWriter
        let traces: Collector<String>
        let outcomes: Collector<JobRecordOutcome>

        func record(_ job: BackgroundJobResult) {
            let outcomes = self.outcomes
            pass.recordJobFinished(job) { outcomes.append($0) }
        }
    }

    private static func rig(
        credential: VoiceCredential? = VoiceCredential(kind: .anthropicAPIKey, token: "primary-key"),
        model: String? = nil,
        boardsAsked: Collector<UUID>? = nil,
        transport: StubTransport = StubTransport(),
        store: FactStore = tempStore(),
        resolveFallback: @escaping @Sendable (UUID) async -> ModelFallbackRoute? = { _ in nil },
        ledger: (any ConversationLedger)? = nil,
        boardItems: @escaping @Sendable (UUID) -> String = { _ in "" },
        transcriptPath: @escaping @Sendable (String, String) -> String? = { _, _ in nil }
    ) -> Rig {
        let traces = Collector<String>()
        let fallback = FallbackWriter()
        let pass = WorkingMemoryPass(
            fallback: fallback, store: store,
            config: { WorkingMemoryConfig() },
            route: { boardID in
                boardsAsked?.append(boardID)
                return credential.map { MemoryRoute(credential: $0, model: model) }
            },
            resolveFallback: resolveFallback,
            ledger: ledger,
            boardItems: boardItems,
            project: { _ in "" },
            transcriptPath: transcriptPath,
            transport: transport,
            clock: { Date(timeIntervalSince1970: 2_000) },
            trace: { traces.append($0) }
        )
        return Rig(pass: pass, store: store, transport: transport, fallback: fallback, traces: traces,
                   outcomes: Collector())
    }

    private static func seed(_ store: FactStore, board: UUID = WorkingMemoryPassTests.board) throws {
        try store.save(WorkingMemory(boardID: board, repoPath: "/repo", version: 0, disk: "Old disk.", cache: [],
                                     updatedAt: Date(timeIntervalSince1970: 0), producedByJob: nil,
                                     transcriptOffsets: [:]),
                       expectedVersion: 0)
    }

    /// A memory with entries from more than one writer, for the addressed
    /// writes of VOI-175.
    private static func seedMixed(_ store: FactStore, board: UUID = WorkingMemoryPassTests.board) throws {
        try store.save(WorkingMemory(
            boardID: board, repoPath: "/repo", version: 0, disk: "Old disk.",
            cache: [
                WorkingMemory.CacheEntry(id: "runway", text: "Old runway note.", source: "manager",
                                         writtenAt: Date(timeIntervalSince1970: 100)),
                WorkingMemory.CacheEntry(id: "stale", text: "No longer useful.", source: "manager",
                                         writtenAt: Date(timeIntervalSince1970: 100)),
                WorkingMemory.CacheEntry(id: "island-7", text: "An island landed.", source: "painter",
                                         writtenAt: Date(timeIntervalSince1970: 100)),
            ],
            updatedAt: Date(timeIntervalSince1970: 0), producedByJob: nil, transcriptOffsets: [:]),
            expectedVersion: 0)
    }

    // MARK: - Addressed writes (VOI-175)

    @Test("an answer with no <disk> leaves the disk as it was")
    func noDiskLeavesDiskUnchanged() async throws {
        let store = Self.tempStore()
        try Self.seedMixed(store)
        let transport = StubTransport([StubTransport.ok("""
        <entry id="runway" source="manager">Six frames, 480 ms.</entry>
        <reasons>Answered the runway question.</reasons>
        """)])
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(rig.outcomes.items == [.saved])
        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.disk == "Old disk.")
        #expect(memory.version == 2)
    }

    /// VOI-221 (R12): `producedByJob` names the disk's author. A run that
    /// changed only the cache keeps it, so the first L1's check and the
    /// empty-folder marker still see who wrote the disk.
    @Test("an answer with no <disk> keeps the disk's author; one with a disk names the job")
    func cacheOnlyRunKeepsAuthor() async throws {
        let store = Self.tempStore()
        try store.save(WorkingMemory(boardID: Self.board, repoPath: "/repo", version: 0, disk: "Old disk.",
                                     cache: [], updatedAt: Date(timeIntervalSince1970: 0),
                                     producedByJob: BoardMemoryWriter.producedBy, transcriptOffsets: [:]),
                       expectedVersion: 0)
        let transport = StubTransport([
            StubTransport.ok("<entry id=\"runway\" source=\"manager\">Six frames.</entry>"),
            StubTransport.ok(),
        ])
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        var memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.cache.map(\.id) == ["runway"])
        #expect(memory.producedByJob == BoardMemoryWriter.producedBy)

        rig.record(Self.job("j2"))
        #expect(await rig.outcomes.wait(for: 2))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.disk == "A voice app.")
        #expect(memory.producedByJob == "j2")
    }

    @Test("the pass applies the answer as upserts and removals, keeping what it did not name")
    func upsertsAndRemovalsApply() async throws {
        let store = Self.tempStore()
        try Self.seedMixed(store)
        let transport = StubTransport([StubTransport.ok("""
        <disk>A voice app.</disk>
        <entry id="runway" source="manager">Six frames, 480 ms.</entry>
        <remove id="stale"/>
        <reasons>Updated the runway, dropped the stale one.</reasons>
        """)])
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.disk == "A voice app.")
        let byID = Dictionary(uniqueKeysWithValues: memory.cache.map { ($0.id, $0) })
        #expect(memory.cache.count == 2)
        // The named manager entry is replaced, the named one removed.
        #expect(byID["runway"]?.text == "Six frames, 480 ms.")
        #expect(byID["runway"]?.writtenAt == Date(timeIntervalSince1970: 2_000))
        #expect(byID["stale"] == nil)
        // Another writer's entry, not named, is kept untouched.
        #expect(byID["island-7"]?.text == "An island landed.")
        #expect(byID["island-7"]?.source == "painter")
        #expect(byID["island-7"]?.writtenAt == Date(timeIntervalSince1970: 100))
        #expect(memory.producedByJob == "j1")
    }

    @Test("an entry the answer does not name keeps its own write time")
    func unnamedEntryKeepsWriteTime() async throws {
        let store = Self.tempStore()
        try Self.seedMixed(store)
        let transport = StubTransport([StubTransport.ok("<entry id=\"new\" source=\"manager\">Fresh.</entry>")])
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.cache.map(\.id).sorted() == ["island-7", "new", "runway", "stale"])
        let byID = Dictionary(uniqueKeysWithValues: memory.cache.map { ($0.id, $0) })
        #expect(byID["runway"]?.writtenAt == Date(timeIntervalSince1970: 100))
        #expect(byID["new"]?.writtenAt == Date(timeIntervalSince1970: 2_000))
    }

    // MARK: - Forwarding

    @Test("a job with no board goes to the old writer")
    func noBoardForwards() async {
        let rig = Self.rig()
        rig.record(Self.job("j1", board: nil))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.fallback.jobs == ["j1"])
        #expect(rig.transport.requests.isEmpty)
    }

    // MARK: - One run

    @Test("one job makes one call and one save at the next version, with a trace line")
    func oneJobOneSave() async throws {
        let store = Self.tempStore()
        try Self.seed(store)
        let rig = Self.rig(store: store, ledger: StubLedger(), boardItems: { _ in "Card: Runway" })
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(rig.outcomes.items == [.saved])
        #expect(rig.fallback.jobs.isEmpty)
        try #require(rig.transport.requests.count == 1)
        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.version == 2)
        #expect(memory.disk == "A voice app.")
        #expect(memory.cache.map(\.id) == ["runway", "tests"])
        #expect(memory.cache.map(\.source) == ["lookup", "dispatch"])
        #expect(memory.producedByJob == "j1")
        #expect(memory.updatedAt == Date(timeIntervalSince1970: 2_000))

        let user = try #require(rig.transport.users.first)
        #expect(user.contains("Old disk."))
        #expect(user.contains("detail j1"))
        #expect(user.contains("They talked about speech."))
        #expect(user.contains("what is the runway on \(Self.board.uuidString)?"))
        #expect(user.contains("Card: Runway"))

        let body = try #require(try JSONSerialization.jsonObject(with: rig.transport.requests[0].httpBody!)
            as? [String: Any])
        #expect(body["max_tokens"] as? Int == 50_000)
        #expect(body["model"] as? String == ModelCatalog.Role.memoryManagerClaude)

        let line = "working memory board=\(Self.board.uuidString) outcome=saved v=2 disk=12chars cache=2entries "
            + "in=1200tok out=340tok stop=end_turn"
        #expect(rig.traces.items.contains(line), "traces: \(rig.traces.items)")
    }

    // MARK: - A job already in the memory

    private static func seedRecorded(_ store: FactStore, _ ids: [String]) throws {
        var memory = WorkingMemory(boardID: board, repoPath: "/repo", version: 0, disk: "Old disk.", cache: [],
                                   updatedAt: Date(timeIntervalSince1970: 0), producedByJob: nil,
                                   transcriptOffsets: [:])
        memory.recordJobIDs(ids)
        try store.save(memory, expectedVersion: 0)
    }

    @Test("a job already recorded in the memory is skipped with no model call")
    func recordedJobSkipped() async throws {
        let store = Self.tempStore()
        try Self.seedRecorded(store, ["j1"])
        let rig = Self.rig(store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.outcomes.items == [.skipped("already in memory")])
        #expect(rig.transport.requests.isEmpty)
        #expect(try store.load(boardID: Self.board)?.version == 1)
    }

    @Test("a batch mixing recorded and new jobs runs only the new ones, and the save records every id")
    func mixedBatchRunsOnlyNew() async throws {
        let store = Self.tempStore()
        try Self.seedRecorded(store, ["old"])
        let transport = StubTransport()
        transport.gate("detail first")
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("first"))
        #expect(await waitUntil { transport.requests.count == 1 })
        rig.record(Self.job("old"))
        rig.record(Self.job("second"))
        transport.open("detail first")
        #expect(await rig.outcomes.wait(for: 3))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(transport.requests.count == 2)
        let followUp = try #require(transport.users.last)
        #expect(followUp.contains("detail second"))
        #expect(!followUp.contains("detail old"))
        #expect(rig.outcomes.items.filter { $0 == .skipped("already in memory") }.count == 1)
        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.recordedJobIDs == ["old", "first", "second"])
    }

    @Test("a save appends the covered job ids, and the same job again adds nothing")
    func saveAppendsIDs() async throws {
        let rig = Self.rig()
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(try rig.store.load(boardID: Self.board)?.recordedJobIDs == ["j1"])

        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 2))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.outcomes.items == [.saved, .skipped("already in memory")])
        #expect(rig.transport.requests.count == 1)
        #expect(try rig.store.load(boardID: Self.board)?.version == 1)
    }

    // MARK: - Coalescing

    @Test("three jobs finishing during a run make exactly one follow-up run that covers all three")
    func coalesces() async throws {
        let transport = StubTransport()
        transport.gate("detail first")
        let rig = Self.rig(transport: transport)
        rig.record(Self.job("first"))
        #expect(await waitUntil { transport.requests.count == 1 })

        rig.record(Self.job("second"))
        rig.record(Self.job("third"))
        rig.record(Self.job("fourth"))
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(transport.requests.count == 1, "a held job must not start its own run")

        transport.open("detail first")
        #expect(await rig.outcomes.wait(for: 4))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(transport.requests.count == 2)
        let followUp = try #require(transport.users.last)
        for id in ["second", "third", "fourth"] {
            #expect(followUp.contains("detail \(id)"), "follow-up is missing \(id)")
        }
        #expect(!followUp.contains("detail first"))
        #expect(rig.outcomes.items == [.saved, .saved, .saved, .saved])
        #expect(try rig.store.load(boardID: Self.board)?.version == 2)
        #expect(try rig.store.load(boardID: Self.board)?.producedByJob == "second,third,fourth")
    }

    @Test("two boards run independently: a held run on one does not delay the other")
    func boardsIndependent() async throws {
        let transport = StubTransport()
        transport.gate("detail slow")
        let rig = Self.rig(transport: transport)
        let slow = Collector<JobRecordOutcome>()
        let fast = Collector<JobRecordOutcome>()
        rig.pass.recordJobFinished(Self.job("slow")) { slow.append($0) }
        #expect(await waitUntil { transport.requests.count == 1 })
        rig.pass.recordJobFinished(Self.job("fast", board: Self.otherBoard)) { fast.append($0) }

        #expect(await fast.wait(for: 1))
        #expect(slow.items.isEmpty)
        #expect(try rig.store.load(boardID: Self.otherBoard)?.version == 1)

        transport.open("detail slow")
        #expect(await slow.wait(for: 1))
        #expect(try rig.store.load(boardID: Self.board)?.version == 1)
    }

    // MARK: - Failures

    @Test("a truncated answer is retried once with the shorter-memory note, then left unsaved")
    func truncationRetriesOnce() async throws {
        let store = Self.tempStore()
        try Self.seed(store)
        let transport = StubTransport([StubTransport.ok(stop: "max_tokens"), StubTransport.ok(stop: "max_tokens")])
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(rig.outcomes.items == [.truncated])
        try #require(transport.requests.count == 2)
        #expect(!transport.users[0].contains(MemoryManagerPrompt.shorterMemoryNote))
        #expect(transport.users[1].contains(MemoryManagerPrompt.shorterMemoryNote))
        let memory = try #require(try store.load(boardID: Self.board))
        #expect(memory.version == 1)
        #expect(memory.disk == "Old disk.")
        #expect(rig.traces.items.contains { $0.contains("outcome=truncated v=1") && $0.contains("stop=max_tokens") })
    }

    @Test("a truncated answer followed by a complete one saves")
    func truncationThenSave() async throws {
        let transport = StubTransport([StubTransport.ok(stop: "length"), StubTransport.ok()])
        let rig = Self.rig(transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.saved])
        #expect(transport.requests.count == 2)
    }

    @Test("a refusal is retried on the board agent's direct route, and saves there")
    func refusalFallsBack() async throws {
        let transport = StubTransport([.failure(.refused(provider: "api.inceptionlabs.ai", message: "no")),
                                       StubTransport.ok()])
        let store = Self.tempStore()
        let traces = Collector<String>()
        // A chat-completions route runs on the model named in the config.
        let configured = WorkingMemoryPass(
            fallback: FallbackWriter(), store: store,
            config: { WorkingMemoryConfig() },
            route: { _ in MemoryRoute(credential: VoiceCredential(kind: .customAPIKey, token: "custom",
                                                                  baseURL: "https://example.test/v1"),
                                      model: "mercury-2") },
            resolveFallback: { _ in
                ModelFallbackRoute(route: "claudeAccount",
                                              credential: VoiceCredential(kind: .anthropicAPIKey, token: "fallback-key"),
                                              model: "claude-sonnet-5", authorize: nil)
            },
            project: { _ in "" }, transport: transport, trace: { traces.append($0) })
        let outcomes = Collector<JobRecordOutcome>()
        configured.recordJobFinished(Self.job("j1")) { outcomes.append($0) }
        #expect(await outcomes.wait(for: 1))

        #expect(outcomes.items == [.saved])
        try #require(transport.requests.count == 2)
        #expect(transport.requests[0].url?.host == "example.test")
        #expect(traces.items.contains { $0.contains("outcome=saved v=1") })
        #expect(transport.requests[1].value(forHTTPHeaderField: "x-api-key") == "fallback-key")
        let body = try #require(try JSONSerialization.jsonObject(with: transport.requests[1].httpBody!)
            as? [String: Any])
        #expect(body["max_tokens"] as? Int == 50_000)
        #expect(body["model"] as? String == ModelCatalog.Role.memoryManagerClaude)
    }

    @Test("a refusal with no direct route to fall back on completes refused and saves nothing")
    func refusalWithoutFallback() async throws {
        let transport = StubTransport([.failure(.refused(provider: "api.anthropic.com", message: "no"))])
        let rig = Self.rig(transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.refused])
        #expect(try rig.store.load(boardID: Self.board) == nil)
        #expect(rig.traces.items.contains { $0.contains("outcome=refused") })
    }

    @Test("an answer that does not parse fails and saves nothing")
    func parseFailure() async throws {
        let transport = StubTransport([StubTransport.ok("<disk>cut off")])
        let rig = Self.rig(transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        guard case .failed = rig.outcomes.items.first else {
            Issue.record("expected .failed, got \(rig.outcomes.items)")
            return
        }
        #expect(try rig.store.load(boardID: Self.board) == nil)
        #expect(rig.traces.items.contains { $0.contains("outcome=failed v=0") })
    }

    @Test("a save that finds a newer version re-reads the memory and runs once more")
    func staleVersionReruns() async throws {
        let store = Self.tempStore()
        let transport = StubTransport()
        transport.duringCall = { number in
            guard number == 1 else { return }
            // Another writer saves while the first call is out.
            _ = try? store.save(WorkingMemory(boardID: WorkingMemoryPassTests.board, repoPath: nil, version: 0,
                                              disk: "Written meanwhile.", cache: [], updatedAt: Date(),
                                              producedByJob: "other", transcriptOffsets: [:]),
                                expectedVersion: 0)
        }
        let rig = Self.rig(transport: transport, store: store)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))

        #expect(rig.outcomes.items == [.saved])
        try #require(transport.requests.count == 2)
        #expect(transport.users[1].contains("Written meanwhile."))
        #expect(try store.load(boardID: Self.board)?.version == 2)
    }

    @Test("the transcript offset advances only when a save succeeds")
    func transcriptOffsetOnlyOnSave() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-transcript-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let transcript = dir.appendingPathComponent("s1.jsonl")
        let first = """
        {"uuid":"u1","parentUuid":null,"type":"user","message":{"role":"user","content":"find the runway"}}
        {"uuid":"u2","parentUuid":"u1","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"FIRST-READ the runway is six frames"}]}}

        """
        try Data(first.utf8).write(to: transcript)
        let size = UInt64(first.utf8.count)

        let store = Self.tempStore()
        try Self.seed(store)
        let transport = StubTransport([StubTransport.ok("not a memory"), StubTransport.ok()])
        let path = transcript.path
        let rig = Self.rig(transport: transport, store: store, transcriptPath: { session, cwd in
            session == "s1" && cwd == "/repo" ? path : nil
        })

        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        try #require(transport.users.count == 1)
        #expect(transport.users[0].contains("FIRST-READ the runway is six frames"))
        #expect(try store.load(boardID: Self.board)?.transcriptOffsets == [:])

        rig.record(Self.job("j2"))
        #expect(await rig.outcomes.wait(for: 2))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        try #require(transport.users.count == 2)
        #expect(transport.users[1].contains("FIRST-READ"), "an unsaved run's transcript is read again")
        #expect(try store.load(boardID: Self.board)?.transcriptOffsets == ["s1": Int(size)])

        let more = """
        {"uuid":"u3","parentUuid":"u2","type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"SECOND-READ it takes 480 ms"}]}}

        """
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(more.utf8))
        try handle.close()

        rig.record(Self.job("j3"))
        #expect(await rig.outcomes.wait(for: 3))
        #expect(await rig.pass.drainOffPool(timeout: 5))
        let third = try #require(transport.users.last)
        #expect(third.contains("SECOND-READ it takes 480 ms"))
        #expect(!third.contains("FIRST-READ"))
    }

    private static let chatGPT = VoiceCredential(kind: .chatGPTSubscription, token: "")

    private static func usage(_ output: Int?, text: String = StubTransport.memoryText,
                              stop: String = "completed") -> Result<ModelReply, ModelCallFailure> {
        .success(ModelReply(text: text, stopReason: stop, inputTokens: 900, outputTokens: output))
    }

    @Test("a Codex board on the ChatGPT account runs the Codex memory default (gpt-6-sol) with no output limit, and saves under 50,000 tokens")
    func chatGPTRouteRuns() async throws {
        let transport = StubTransport([Self.usage(49_000)])
        let rig = Self.rig(credential: Self.chatGPT, model: ModelCatalog.Role.memoryManagerCodex, transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.saved])
        let request = try #require(transport.requests.first)
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == ModelCatalog.Role.memoryManagerCodex)
        #expect(body["max_output_tokens"] == nil)
        #expect(try rig.store.load(boardID: Self.board)?.version == 1)
    }

    @Test("on the ChatGPT account, usage over 50,000 output tokens is truncated: retried shorter, then nothing saved")
    func chatGPTUsageOverCap() async throws {
        let transport = StubTransport([Self.usage(50_001), Self.usage(50_001)])
        let rig = Self.rig(credential: Self.chatGPT, model: ModelCatalog.Role.memoryManagerCodex, transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.truncated])
        #expect(transport.requests.count == 2)
        #expect(try rig.store.load(boardID: Self.board) == nil)
    }

    @Test("on the ChatGPT account, a stream cut at the character cap is truncated")
    func chatGPTCharacterCapTruncated() async throws {
        let transport = StubTransport([Self.usage(nil, stop: MemoryManagerCall.characterCapStopReason),
                                       Self.usage(40_000)])
        let rig = Self.rig(credential: Self.chatGPT, model: ModelCatalog.Role.memoryManagerCodex, transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.saved])
        #expect(transport.requests.count == 2)
    }

    @Test("a refusal falls through to the ChatGPT account route, under the same cap")
    func refusalFallsThroughToChatGPT() async throws {
        let transport = StubTransport([.failure(.refused(provider: "api.anthropic.com", message: "no")),
                                       Self.usage(30_000)])
        let rig = Self.rig(transport: transport, resolveFallback: { _ in
            ModelFallbackRoute(route: "chatGPTAccount", credential: Self.chatGPT,
                                          model: ModelCatalog.Role.authoringChatGPT, authorize: nil)
        })
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.saved])
        #expect(transport.requests.last?.url?.absoluteString == "https://chatgpt.com/backend-api/wham/responses")
    }

    @Test("on the ChatGPT account, a reply with no usage is failed, because the cap cannot be checked")
    func chatGPTMissingUsage() async throws {
        let transport = StubTransport([Self.usage(nil)])
        let rig = Self.rig(credential: Self.chatGPT, model: ModelCatalog.Role.memoryManagerCodex, transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.failed("no usage reported; cap unverifiable")])
        #expect(try rig.store.load(boardID: Self.board) == nil)
    }

    @Test("a Codex board's gpt-sol route on an OpenAI key runs with max_output_tokens 50000, asked for that board")
    func gptSolRouteRuns() async throws {
        let asked = Collector<UUID>()
        let transport = StubTransport([StubTransport.ok(stop: "completed")])
        let rig = Self.rig(credential: VoiceCredential(kind: .openAIAPIKey, token: "k"), model: "gpt-5.6-sol",
                           boardsAsked: asked, transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.saved])
        #expect(asked.items == [Self.board])
        let request = try #require(transport.requests.first)
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "gpt-5.6-sol")
        #expect(body["max_output_tokens"] as? Int == 50_000)
    }

    @Test("a gpt-sol answer that stops at max_output_tokens is retried shorter, then discarded")
    func gptSolTruncation() async throws {
        let transport = StubTransport([StubTransport.ok(stop: "max_output_tokens"),
                                       StubTransport.ok(stop: "max_output_tokens")])
        let rig = Self.rig(credential: VoiceCredential(kind: .openAIAPIKey, token: "k"), model: "gpt-5.6-sol",
                           transport: transport)
        rig.record(Self.job("j1"))
        #expect(await rig.outcomes.wait(for: 1))
        #expect(rig.outcomes.items == [.truncated])
        #expect(transport.requests.count == 2)
    }

    // MARK: - Drain

    @Test("drain waits for a run in flight, and gives up when it outlasts the timeout")
    func drainWaits() async throws {
        let transport = StubTransport()
        transport.gate("detail j1")
        let rig = Self.rig(transport: transport)
        rig.record(Self.job("j1"))
        #expect(await waitUntil { transport.requests.count == 1 })

        #expect(rig.pass.drain(timeout: 0.1) == false)
        #expect(rig.outcomes.items.isEmpty)

        transport.open("detail j1")
        let drained = await rig.pass.drainOffPool(timeout: 5)
        #expect(drained)
        #expect(rig.outcomes.items == [.saved])
    }

    @Test("drain with nothing in flight returns at once")
    func drainIdle() {
        #expect(Self.rig().pass.drain(timeout: 0.01))
    }

    @Test("no prompt a model reads calls itself the memory manager or calls L1 the memory (VOI-221)")
    func promptsSayKnowledgeBase() {
        let jevInstruction = L1UpdateCheck.question["instructions"] as? String ?? ""
        let prompts = [MemoryManagerPrompt.boardCreation, MemoryManagerPrompt.instruction,
                       MemoryManagerPrompt.turnNote, MemoryManagerPrompt.shorterMemoryNote,
                       ArchivistPrompt.overview, ArchivistPrompt.job,
                       L1UpdateCheck.modelSystem, jevInstruction]
        for p in prompts {
            #expect(!p.lowercased().contains("memory manager"), "\(p.prefix(60))")
            #expect(!p.lowercased().contains("memory (l1)"), "\(p.prefix(60))")
            #expect(!p.lowercased().contains("working memory"), "\(p.prefix(60))")
            #expect(!p.lowercased().contains("the memory"), "\(p.prefix(60))")
        }
        #expect(MemoryManagerPrompt.boardCreation.contains("knowledge base manager"))
        #expect(MemoryManagerPrompt.boardCreation.contains("knowledge base (L1)"))
        #expect(MemoryManagerPrompt.instruction.contains("knowledge base (L1)"))
        #expect(ArchivistPrompt.overview.contains("knowledge base manager"))
        #expect(MemoryManagerPrompt.shorterMemoryNote
                == "Your previous answer ran out of room. Write a shorter knowledge base.")
        #expect(L1UpdateCheck.modelSystem.contains("knowledge base"))
        #expect(jevInstruction.contains("knowledge base"))
    }

    @Test("the voice model's preamble, recall tool and recall nudges say knowledge base, not memory (VOI-221)")
    func voiceTextSaysKnowledgeBase() {
        let texts = [VoiceContext.roleStatement, VoiceTool.recall.description,
                     VoiceTool.sendToSession.description,
                     ReplyProcessor.recallNudge(query: "q", found: true),
                     ReplyProcessor.recallNudge(query: "q", found: false)]
        for t in texts {
            #expect(!t.lowercased().contains("working memory"), "\(t.prefix(60))")
            #expect(!t.lowercased().contains("board memory"), "\(t.prefix(60))")
        }
        #expect(VoiceContext.roleStatement.contains("the board's knowledge base"))
        #expect(VoiceTool.recall.description.contains("Search the board's knowledge base"))
        #expect(ReplyProcessor.recallNudge(query: "q", found: false).contains("nothing in the board's knowledge base"))
    }
}

private func waitUntil(_ seconds: TimeInterval = 10, _ condition: @Sendable () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    return condition()
}
