import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Work
@testable import TestSupport

// VOI-148 glue: `SessionManager` installs `WorkingMemoryPass` in front of the
// fact-store writer when the app hands it a `WorkingMemoryWiring`. With the
// setting off, jobs reach the old writer exactly as before; with it on, the
// memory manager runs and its issues land in Activity as "Working memory".
// Stub transport, temp directories, no network.

/// Records every job it is handed and completes `.saved`.
private final class OldWriter: FactStoreWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _jobs: [BackgroundJobResult] = []
    var jobs: [BackgroundJobResult] { lock.lock(); defer { lock.unlock() }; return _jobs }

    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        lock.lock(); _jobs.append(job); lock.unlock()
        completion(.saved)
    }
}

/// Completes every job `.failed`.
private final class FailingWriter: FactStoreWriting, @unchecked Sendable {
    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult { FactStorePass.PassResult() }
    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        completion(.failed("disk full"))
    }
}

/// Counts calls and answers every one with the same result.
private final class CountingTransport: @unchecked Sendable, ModelCalling {
    private let lock = NSLock()
    private var _calls = 0
    private let reply: Result<ModelReply, ModelCallFailure>
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }

    init(_ reply: Result<ModelReply, ModelCallFailure>) { self.reply = reply }

    private func bump() { lock.lock(); _calls += 1; lock.unlock() }

    func call(_ call: ModelCall) async -> Result<ModelReply, ModelCallFailure> {
        bump()
        return reply
    }
}

@MainActor
@Suite("SessionManager — the working memory pass is installed")
struct WorkingMemoryInstallTests {

    private nonisolated static let answer = LookupAnswer(spoken: "Two callers.", detail: "A.swift and B.swift.")

    private static let answeringRunner: LookupCoordinator.Runner = { _, _, _, _, _, _ in
        .success(WorkingMemoryInstallTests.answer)
    }

    private func scratch(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wm-install-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func wiring(transport: CountingTransport) throws -> WorkingMemoryWiring {
        WorkingMemoryWiring(
            config: { WorkingMemoryConfig() },
            route: { _ in MemoryRoute(credential: VoiceCredential(kind: .anthropicAPIKey, token: "test-key"), model: nil) },
            store: FactStore(directory: try scratch("facts"), boardsDirectory: try scratch("boards")),
            project: { _ in "" },
            transcriptPath: { _, _ in nil },
            transport: transport
        )
    }

    private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func answeredLookup(on manager: SessionManager) async -> Board {
        let template = Board.headless(name: "b", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        let run = manager.lookUp("who calls ProcessRunner?", from: manager.session(for: board)!)
        _ = await eventually { manager.lookups.runs.first { $0.id == run.id }?.state.isTerminal == true }
        return board
    }

    @Test("an injected memory store is the one a deleted board's memory is removed from (VOI-146)")
    func injectedMemoryStoreIsPurged() async throws {
        let memoryStore = FactStore(directory: try scratch("memfacts"), boardsDirectory: try scratch("memboards"))
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     facts: OldWriter(),
                                     workingMemory: try wiring(transport: CountingTransport(
                                        .failure(.http(status: 500, body: "unused")))),
                                     memoryStore: memoryStore)
        let board = manager.createBoard(name: "b", cwd: "/repo",
                                        target: Board.headless(name: "b", cwd: "/repo", agent: .claude).target)
        try memoryStore.save(WorkingMemory(boardID: board.id, repoPath: "/repo", version: 0, disk: "d", cache: [],
                                           updatedAt: Date(), producedByJob: nil, transcriptOffsets: [:]),
                             expectedVersion: 0)

        manager.deleteBoard(board)
        #expect(try memoryStore.load(boardID: board.id) == nil)
    }

    @Test("the memory manager runs, and its failure is a Working memory row in Activity")
    func settingOnRunsTheManager() async throws {
        let writer = OldWriter()
        let transport = CountingTransport(.failure(.http(status: 500, body: "boom")))
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: writer,
                                     workingMemory: try wiring(transport: transport))
        _ = await answeredLookup(on: manager)

        #expect(await eventually { manager.log.contains { $0.title == "Working memory" } })
        let row = try #require(manager.log.first { $0.title == "Working memory" })
        #expect(row.kind == .failure)
        #expect(row.detail.hasPrefix("Working memory not updated: http 500"))
        #expect(transport.calls == 1)
        #expect(writer.jobs.isEmpty)
    }

    @Test("a failed lookup memory run is one Working memory row, not also a Fact store issue row")
    func settingOnFailureIsOneRow() async throws {
        let transport = CountingTransport(.failure(.http(status: 500, body: "boom")))
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: OldWriter(),
                                     workingMemory: try wiring(transport: transport))
        _ = await answeredLookup(on: manager)

        #expect(await eventually { manager.log.contains { $0.title == "Working memory" } })
        // Both rows hop to the main actor separately; give the second one time to land.
        try? await Task.sleep(nanoseconds: 300_000_000)
        #expect(manager.log.filter { $0.title == "Working memory" }.count == 1)
        #expect(!manager.log.contains { $0.title == "Fact store issue" },
                "rows: \(manager.log.map { "\($0.title): \($0.detail)" })")
    }

    @Test("no wiring: a failed lookup job is still a Fact store issue row, as before")
    func noWiringFailureIsFactStoreIssue() async throws {
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: FailingWriter())
        _ = await answeredLookup(on: manager)
        #expect(await eventually { manager.log.contains { $0.title == "Fact store issue" } })
    }

    @Test("no wiring: the writer is used directly, as before VOI-148")
    func noWiringIsToday() async throws {
        let writer = OldWriter()
        let manager = SessionManager(boardStore: BoardStore(directory: try scratch("store")),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: writer)
        _ = await answeredLookup(on: manager)
        #expect(await eventually { writer.jobs.count == 1 })
    }
}

@Suite("WorkingMemoryConfig — read from the app's settings")
struct WorkingMemoryConfigSettingsTests {

    @Test("defaults: medium effort, RAG off")
    func defaults() {
        let config = WorkingMemoryConfig(settings: VoiceTuningSettings(firstChunkCharacters: 40))
        #expect(config == WorkingMemoryConfig(effort: "medium", retrievalEnabled: false))
    }

    @Test("the setting's own values are carried through")
    func carried() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryEffort: "high")
        #expect(WorkingMemoryConfig(settings: settings, retrievalEnabled: true)
                == WorkingMemoryConfig(effort: "high", retrievalEnabled: true))
    }
}

@Suite("MemoryModelPlan — the memory model follows the board's agent unless the setting names one")
struct MemoryModelPlanTests {

    private static let claudeBoard = Board(name: "c", cwd: "/r", target: .headless(agent: .claude, sessionID: UUID()))
    private static let codexBoard = Board(name: "x", cwd: "/r", target: .headless(agent: .codex, sessionID: UUID()))

    private static func settings(_ model: String?, route: AuthoringRoute = .claudeAccount,
                                 authoringModel: String = "") -> VoiceTuningSettings {
        VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: route, authoringModel: authoringModel,
                            workingMemoryModel: model)
    }

    @Test("default on a Claude board: claude-opus-5-5 on the Anthropic route")
    func defaultClaude() {
        #expect(MemoryModelPlan.resolve(settings: Self.settings(nil), board: Self.claudeBoard) == .claude(model: "claude-opus-5-5"))
        #expect(MemoryModelPlan.resolve(settings: Self.settings(nil, route: .chatGPTAccount), board: nil)
                == .claude(model: "claude-opus-5-5"))
    }

    @Test("default on a Codex board: gpt-sol on the OpenAI route")
    func defaultCodex() {
        #expect(MemoryModelPlan.resolve(settings: Self.settings(nil), board: Self.codexBoard) == .openAI(model: "gpt-6-sol"))
    }

    @Test("an empty or blank string is the board's agent")
    func emptyIsBoardAgent() {
        #expect(WorkingMemoryModelChoice(stored: "") == .boardAgent)
        #expect(WorkingMemoryModelChoice(stored: "  ") == .boardAgent)
        #expect(MemoryModelPlan.resolve(settings: Self.settings(""), board: Self.codexBoard) == .openAI(model: "gpt-6-sol"))
    }

    /// A choice stored before VOI-217 ("claude-opus-5", "gpt-5.6-sol") is
    /// still the Claude Opus or GPT-Sol choice, and runs on its current model.
    @Test("an explicit choice overrides the board's agent")
    func explicitOverrides() {
        #expect(MemoryModelPlan.resolve(settings: Self.settings("claude-opus-5"), board: Self.codexBoard)
                == .claude(model: "claude-opus-5-5"))
        #expect(MemoryModelPlan.resolve(settings: Self.settings("gpt-5.6-sol"), board: Self.claudeBoard)
                == .openAI(model: "gpt-6-sol"))
    }

    @Test("on the custom endpoint: a typed model, else the endpoint's model, stays on the endpoint")
    func customEndpoint() {
        #expect(MemoryModelPlan.resolve(settings: Self.settings("big-one", route: .customEndpoint, authoringModel: "mercury-2"),
                                        board: Self.codexBoard) == .authoringRoute(model: "big-one"))
        #expect(MemoryModelPlan.resolve(settings: Self.settings(nil, route: .customEndpoint, authoringModel: "mercury-2"),
                                        board: Self.codexBoard) == .authoringRoute(model: "mercury-2"))
        #expect(MemoryModelPlan.resolve(settings: Self.settings(nil, route: .customEndpoint, authoringModel: ""),
                                        board: Self.claudeBoard) == .authoringRoute(model: nil))
    }

    @Test("the picker's values round-trip through the settings rows")
    func pickerRoundTrip() {
        for choice in WorkingMemoryModelChoice.pickerChoices + [.custom("mercury-2")] {
            let app = AppConfig(VoiceTuningSettings(firstChunkCharacters: 40, workingMemoryModel: choice.stored))
            let back = AppConfig(rows: app.rows)
            #expect(WorkingMemoryModelChoice(stored: back.workingMemoryModel) == choice)
        }
        #expect(WorkingMemoryModelChoice.pickerChoices.map(\.label)
                == ["Matches the board", "Claude Opus", "GPT-Sol", "Claude Sonnet 5.5", "Claude Sonnet 5", "Claude Haiku 4.5", "GPT-5.6 Terra"])
    }
}
