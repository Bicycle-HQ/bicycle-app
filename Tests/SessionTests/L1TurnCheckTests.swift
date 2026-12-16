import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work

// VOI-202: after every committed turn the memory manager makes its own
// background Jev call, separate from the voice turn's, asking one noul
// question: does L1 need updating given the latest turn and the current L1?
// At p ≥ 0.7 it rewrites L1, coalescing like a job's run; below that nothing
// happens. Stub Jev, stub memory-manager transport, temp store.

/// Answers every Jev call with a scripted probability, or an error, and keeps
/// the requests.
final class StubJev: @unchecked Sendable {
    enum Answer { case p(Double), fail }
    private let lock = NSLock()
    private var script: [Answer]
    private var _requests: [URLRequest] = []

    init(_ script: [Answer]) { self.script = script }

    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return _requests }

    private func take(_ request: URLRequest) -> Answer {
        lock.lock(); defer { lock.unlock() }
        _requests.append(request)
        return script.isEmpty ? Answer.p(0) : script.removeFirst()
    }

    var transport: L1UpdateCheck.Transport {
        { [self] request in
            let next = take(request)
            switch next {
            case let .p(value):
                return try JSONSerialization.data(withJSONObject: [
                    "answers": [L1UpdateCheck.questionKey: ["noul": value]],
                ])
            case .fail:
                throw URLError(.timedOut)
            }
        }
    }
}

/// The latest exchange on the board, and nothing else.
private final class TurnLedger: ConversationLedger, @unchecked Sendable {
    func recordTurn(_ scope: ConversationScope, speaker: JournalEvent.Speaker, text: String) throws {}
    func recordEnded(_ scope: ConversationScope, by: JournalEvent.Speaker) throws {}
    func recentTurns(_ scope: ConversationScope, count: Int) throws -> [ConversationMessage] {
        [ConversationMessage(role: .user, text: "Earlier question."),
         ConversationMessage(role: .assistant, text: "Earlier answer."),
         ConversationMessage(role: .user, text: "We decided to drop the Apple embedder."),
         ConversationMessage(role: .assistant, text: "Noted: Granite only from now on.")]
    }
    func allTurns(_ scope: ConversationScope) throws -> [ConversationMessage] { [] }
    func latestSummary(_ scope: ConversationScope) throws -> ConversationSummary? { nil }
    func recordSummary(_ scope: ConversationScope, summary: ConversationSummary) throws {}
    func unsummarisedTokens(_ scope: ConversationScope) throws -> Int { 0 }
}

private final class NoWriter: FactStoreWriting, @unchecked Sendable {
    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        completion(.skipped("fallback"))
    }
}

@Suite("L1 turn check (VOI-202)")
struct L1TurnCheckTests {
    static let board = L1AlwaysOnTests.board
    static let endpoint = JevEndpoint(url: URL(string: "https://jev.example/v1/systemone")!, model: "jev-latest", token: "jev-token")

    struct Rig {
        let pass: WorkingMemoryPass
        let store: FactStore
        let jev: StubJev
        let manager: L1CountingTransport
        let traces: L1Lines
    }

    static func rig(_ answers: [StubJev.Answer], endpoint: JevEndpoint? = L1TurnCheckTests.endpoint,
                    manager: L1CountingTransport = L1CountingTransport(),
                    effort: String = "medium",
                    route: MemoryRoute = MemoryRoute(credential: VoiceCredential(kind: .anthropicAPIKey, token: "k"),
                                                     model: nil)) throws -> Rig {
        let store = L1AlwaysOnTests.tempStore()
        try store.save(WorkingMemory(boardID: board, repoPath: "/repo", version: 0, disk: "The current L1.",
                                     cache: [], updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:]),
                       expectedVersion: 0)
        let jev = StubJev(answers)
        let traces = L1Lines()
        let pass = WorkingMemoryPass(
            fallback: NoWriter(), store: store, config: { WorkingMemoryConfig(effort: effort) },
            route: { _ in route },
            ledger: TurnLedger(), project: { _ in "" }, transcriptPath: { _, _ in nil },
            transport: manager, trace: { traces.append($0) },
            jevEndpoint: { endpoint }, jevTransport: jev.transport)
        return Rig(pass: pass, store: store, jev: jev, manager: manager, traces: traces)
    }

    // MARK: - The request

    @Test("the check is one noul question over the latest turn and the current L1")
    func requestShape() throws {
        let latest = [ConversationMessage(role: .user, text: "We decided X."),
                      ConversationMessage(role: .assistant, text: "Noted.")]
        let request = try L1UpdateCheck.request(endpoint: Self.endpoint, latestTurn: latest,
                                                currentL1: "# PROJECT\nThe current L1.")
        #expect(request.url == Self.endpoint.url)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer jev-token")
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "jev-latest")
        let questions = try #require(body["questions"] as? [String: Any])
        #expect(Array(questions.keys) == [L1UpdateCheck.questionKey])
        let question = try #require(questions[L1UpdateCheck.questionKey] as? [String: Any])
        #expect(question["type"] as? String == "noul")
        let state = try #require(body["state"] as? [String: Any])
        let turn = try #require(state["latest_turn"] as? [[String: Any]])
        #expect(turn.map { $0["text"] as? String } == ["We decided X.", "Noted."])
        #expect(state["current_l1"] as? String == "# PROJECT\nThe current L1.")
    }

    // VOI-210: the check sends the resolved route's model, not a fixed id.
    @Test("own endpoint: the check posts to the resolved URL with the resolved model")
    func ownEndpointModel() throws {
        let endpoint = try #require(SystemOneRoute.resolve(
            route: .ownEndpoint, customEndpoint: "https://jev.mine.example/v1/systemone",
            customModel: "my-jev", customKey: "sk-mine"))
        let request = try L1UpdateCheck.request(endpoint: endpoint,
                                                latestTurn: [ConversationMessage(role: .user, text: "X.")],
                                                currentL1: "L1")
        #expect(request.url?.absoluteString == "https://jev.mine.example/v1/systemone")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-mine")
        let body = try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
        #expect(body["model"] as? String == "my-jev")
    }

    @Test("the latest turn is the last thing the person said and everything after it")
    func latestTurn() {
        let turns = [ConversationMessage(role: .user, text: "a"), ConversationMessage(role: .assistant, text: "b"),
                     ConversationMessage(role: .user, text: "c"), ConversationMessage(role: .context, text: "note"),
                     ConversationMessage(role: .assistant, text: "d")]
        #expect(L1UpdateCheck.latestTurn(turns).map(\.text) == ["c", "note", "d"])
    }

    @Test("the probability is read from the answer; anything else is no answer")
    func probability() throws {
        let data = try JSONSerialization.data(withJSONObject: ["answers": [L1UpdateCheck.questionKey: ["noul": 0.82]]])
        #expect(L1UpdateCheck.probability(from: data) == 0.82)
        #expect(L1UpdateCheck.probability(from: Data("{}".utf8)) == nil)
        #expect(L1UpdateCheck.threshold == 0.7)
    }

    // MARK: - The decision

    @Test("at p = 0.7 the memory manager rewrites L1 once, from the conversation, with no job")
    func atThresholdRewrites() async throws {
        let rig = try Self.rig([.p(0.7)])
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.jev.requests.count == 1)
        #expect(rig.manager.users.count == 1)
        let user = try #require(rig.manager.users.first)
        #expect(!user.contains("# FINISHED JOBS"))
        #expect(user.contains("We decided to drop the Apple embedder."))
        #expect(user.contains(MemoryManagerPrompt.turnNote))
        #expect(try rig.store.load(boardID: Self.board)?.disk == "A detailed L1.")
        #expect(rig.traces.lines.contains { $0.contains("working memory check board=\(Self.board.uuidString) p=0.70 update=yes") })
    }

    @Test("below 0.7 nothing happens")
    func belowThresholdNothing() async throws {
        let rig = try Self.rig([.p(0.69)])
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.jev.requests.count == 1)
        #expect(rig.manager.users.isEmpty)
        #expect(try rig.store.load(boardID: Self.board)?.disk == "The current L1.")
        #expect(rig.traces.lines.contains { $0.contains("p=0.69 update=no source=jev") })
    }

    @Test("Jev answering is traced as the source")
    func jevSourceTraced() async throws {
        let rig = try Self.rig([.p(0.2)])
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.traces.lines.contains { $0.hasSuffix("p=0.20 update=no source=jev") })
    }

    // MARK: - Fallback to the memory model (owner's ruling, 2026-09-25)

    @Test("Jev unreachable: the memory model is asked the same question, and its 0.85 rewrites L1")
    func unreachableFallsBack() async throws {
        let manager = L1CountingTransport(script: ["0.85"])
        let rig = try Self.rig([.fail], manager: manager)
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.jev.requests.count == 1)
        #expect(manager.users.count == 2, "the question, then the rewrite")
        let question = try #require(manager.users.first)
        #expect(question.contains("# LATEST TURN"))
        #expect(question.contains("We decided to drop the Apple embedder."))
        #expect(question.contains("# CURRENT L1"))
        #expect(question.contains("The current L1."))
        #expect(try rig.store.load(boardID: Self.board)?.disk == "A detailed L1.")
        #expect(rig.traces.lines.contains { $0.contains("jev failed:") })
        #expect(rig.traces.lines.contains { $0.hasSuffix("p=0.85 update=yes source=memory-model") })
    }

    @Test("no Jev configured: the memory model answers, and below 0.7 nothing happens")
    func notConfiguredFallsBack() async throws {
        let manager = L1CountingTransport(script: ["0.2"])
        let rig = try Self.rig([.p(1)], endpoint: nil, manager: manager)
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(rig.jev.requests.isEmpty)
        #expect(manager.users.count == 1)
        #expect(try rig.store.load(boardID: Self.board)?.disk == "The current L1.")
        #expect(rig.traces.lines.contains { $0.hasSuffix("p=0.20 update=no source=memory-model") })
    }

    @Test("when neither answers with a probability, nothing changes and the trace says why")
    func neitherAnswers() async throws {
        let manager = L1CountingTransport(script: ["I think it does."])
        let rig = try Self.rig([.fail], manager: manager)
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.users.count == 1)
        #expect(try rig.store.load(boardID: Self.board)?.disk == "The current L1.")
        #expect(rig.traces.lines.contains {
            $0.contains("working memory check board=\(Self.board.uuidString) failed: the memory model's answer had no probability")
        })
    }

    @Test("Jev unreachable: the memory model's check runs at low effort, the rewrite at the configured one")
    func fallbackCheckAtLowEffort() async throws {
        let manager = L1CountingTransport(script: ["0.9"])
        let rig = try Self.rig([.fail], manager: manager, effort: "high")
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.users.count == 2, "the question, then the rewrite")
        #expect(manager.efforts == ["low", "high"])
    }

    @Test("no Jev configured: the memory model's check runs at low effort too")
    func notConfiguredCheckAtLowEffort() async throws {
        let manager = L1CountingTransport(script: ["0.1"])
        let rig = try Self.rig([], endpoint: nil, manager: manager, effort: "max")
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.efforts == ["low"])
    }

    @Test("custom endpoint: the check asks for low effort, the rewrite keeps the endpoint's own")
    func customEndpointCheckAtLowEffort() async throws {
        let manager = L1CountingTransport(script: ["0.9"])
        let custom = VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://llm.example/v1",
                                     effort: .high)
        #expect(custom.wireFormat == .openAIChatCompletions)
        let rig = try Self.rig([.fail], manager: manager, effort: "medium",
                               route: MemoryRoute(credential: custom, model: "served-model"))
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.users.count == 2, "the question, then the rewrite")
        #expect(manager.efforts == ["low", "high"])
    }

    @Test("custom endpoint set to send no effort: the check still asks for low")
    func customEndpointDefaultCheckAtLowEffort() async throws {
        let manager = L1CountingTransport(script: ["0.1"])
        let custom = VoiceCredential(kind: .customAPIKey, token: "k", baseURL: "https://llm.example/v1")
        let rig = try Self.rig([], endpoint: nil, manager: manager,
                               route: MemoryRoute(credential: custom, model: "served-model"))
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.efforts == ["low"])
    }

    @Test("the memory model's probability is the first number from 0 to 1 in its answer")
    func probabilityFromText() {
        #expect(L1UpdateCheck.probability(fromText: "0.85") == 0.85)
        #expect(L1UpdateCheck.probability(fromText: " 1\n") == 1)
        #expect(L1UpdateCheck.probability(fromText: "Probability: .3") == 0.3)
        #expect(L1UpdateCheck.probability(fromText: "85 percent, so 0.85") == 0.85)
        #expect(L1UpdateCheck.probability(fromText: "yes") == nil)
        #expect(L1UpdateCheck.modelSystem.contains("one number from 0 to 1"))
    }

    // MARK: - Coalescing

    @Test("turns that say yes while a rewrite is out make one follow-up rewrite, not one each")
    func coalesced() async throws {
        let manager = L1CountingTransport()
        let gate = DispatchSemaphore(value: 0)
        manager.gate = gate
        let rig = try Self.rig([.p(0.9), .p(0.9), .p(0.9), .p(0.9)], manager: manager)
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        let deadline = Date().addingTimeInterval(5)
        while manager.users.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        #expect(manager.users.count == 1, "the first rewrite is out")
        for _ in 0..<3 {
            rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        }
        let checked = Date().addingTimeInterval(5)
        while rig.jev.requests.count < 4, Date() < checked { try? await Task.sleep(nanoseconds: 5_000_000) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        gate.signal(); gate.signal(); gate.signal(); gate.signal()
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.users.count == 2, "one run, then one follow-up for every turn held behind it")
    }

    @Test("a turn held with a finished job is folded into the job's run")
    func turnFoldsIntoJob() async throws {
        let manager = L1CountingTransport()
        let gate = DispatchSemaphore(value: 0)
        manager.gate = gate
        let rig = try Self.rig([.p(0.9)], manager: manager)
        rig.pass.recordJobFinished(L1AlwaysOnTests.job("j1")) { _ in }
        let deadline = Date().addingTimeInterval(5)
        while manager.users.isEmpty, Date() < deadline { try? await Task.sleep(nanoseconds: 5_000_000) }
        rig.pass.turnRecorded(boardID: Self.board, sessionID: "s1")
        rig.pass.recordJobFinished(L1AlwaysOnTests.job("j2")) { _ in }
        let checked = Date().addingTimeInterval(5)
        while rig.jev.requests.isEmpty, Date() < checked { try? await Task.sleep(nanoseconds: 5_000_000) }
        try? await Task.sleep(nanoseconds: 100_000_000)
        gate.signal(); gate.signal(); gate.signal()
        #expect(await rig.pass.drainOffPool(timeout: 5))
        #expect(manager.users.count == 2)
        #expect(manager.users.last?.contains("brief for j2") == true)
    }
}
