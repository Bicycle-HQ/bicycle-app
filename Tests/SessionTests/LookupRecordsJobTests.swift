import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work
@testable import TestSupport

// VOI-147: an answered lookup on a board reaches the fact-store writer seam
// as one finished job, the same seam dispatches and typed turns already go
// through. Driven through `SessionManager`, because the hook that does it is
// `SessionManager`'s own `lookups.onClosed`.

/// Records every job it is handed and completes `.saved`.
private final class RecordingWriter: FactStoreWriting, @unchecked Sendable {
    private let lock = NSLock()
    private var _jobs: [BackgroundJobResult] = []
    var jobs: [BackgroundJobResult] { lock.lock(); defer { lock.unlock() }; return _jobs }

    func recordDispatched(sessionID: String, repoPath: String?, turnID: String, digest: Digest,
                          at: Date) -> FactStorePass.PassResult {
        FactStorePass.PassResult()
    }

    func recordTyped(sessionID: String, repoPath: String?, turnID: String, message: String,
                     at: Date) -> FactStorePass.PassResult {
        FactStorePass.PassResult()
    }

    func recordJobFinished(_ job: BackgroundJobResult, completion: @escaping @Sendable (JobRecordOutcome) -> Void) {
        lock.lock(); _jobs.append(job); lock.unlock()
        completion(.saved)
    }
}

/// Blocks until released, so a run can be cancelled while it is in flight.
private final class GateRunner: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    var closure: LookupCoordinator.Runner {
        { [gate] _, _, _, _, _, _ in
            gate.wait()
            return .failure(.cancelled)
        }
    }
    func release() { gate.signal() }
}

@MainActor
@Suite("SessionManager — lookups reach the fact-store writer")
struct LookupRecordsJobTests {

    private nonisolated static let answer = LookupAnswer(spoken: "Two callers.", detail: "A.swift and B.swift call it.")

    private static let answeringRunner: LookupCoordinator.Runner = { _, _, _, _, _, _ in
        .success(LookupRecordsJobTests.answer)
    }

    private static let failingRunner: LookupCoordinator.Runner = { _, _, _, _, _, _ in
        .failure(.launchFailed("test runner fails"))
    }

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lookup-records-job-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    private func headlessBoard(_ manager: SessionManager) -> (Board, AgentSession) {
        let template = Board.headless(name: "b", cwd: "/repo", agent: .claude)
        let board = manager.createBoard(name: template.name, cwd: template.cwd, target: template.target)
        return (board, manager.session(for: board)!)
    }

    private func session(id: String) -> AgentSession {
        let json = """
        [{"pid":123,"cwd":"/repo","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    @Test("an answered lookup on a board calls the writer once, with its board and its answer")
    func answeredLookupRecordsOneJob() async throws {
        let writer = RecordingWriter()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: writer)
        let (board, synthetic) = headlessBoard(manager)

        let run = manager.lookUp("who calls ProcessRunner?", from: synthetic)
        #expect(await eventually { manager.lookups.runs.first { $0.id == run.id }?.state.isTerminal == true })
        #expect(await eventually { !writer.jobs.isEmpty })

        #expect(writer.jobs.count == 1)
        let job = try #require(writer.jobs.first)
        #expect(job.boardID == board.id)
        #expect(job.kind == .lookup)
        #expect(job.content == .lookup(Self.answer))
        #expect(job.jobID == run.id.uuidString.lowercased())
        #expect(job.brief == "who calls ProcessRunner?")
        #expect(job.sessionID == synthetic.sessionID)
        #expect(job.repoPath == "/repo")
    }

    @Test("a failed lookup does not reach the writer")
    func failedLookupRecordsNothing() async throws {
        let writer = RecordingWriter()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.failingRunner),
                                     facts: writer)
        let (_, synthetic) = headlessBoard(manager)

        let run = manager.lookUp("q", from: synthetic)
        #expect(await eventually { manager.lookups.runs.first { $0.id == run.id }?.state.isTerminal == true })
        #expect(writer.jobs.isEmpty)
    }

    @Test("a cancelled lookup does not reach the writer")
    func cancelledLookupRecordsNothing() async throws {
        let writer = RecordingWriter()
        let gate = GateRunner()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: gate.closure),
                                     facts: writer)
        let (_, synthetic) = headlessBoard(manager)

        let run = manager.lookUp("q", from: synthetic)
        manager.lookups.cancel(run.id)
        gate.release()
        #expect(manager.lookups.runs.first { $0.id == run.id }?.state == .cancelled)
        // Give the runner's late `.cancelled` return time to land in `finish`.
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(writer.jobs.isEmpty)
    }

    @Test("a lookup the author asked does not reach the writer, even when it is answered")
    func authorLookupRecordsNothing() async throws {
        let writer = RecordingWriter()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: writer)
        let (_, synthetic) = headlessBoard(manager)

        let run = manager.lookUp("what does vad emit?", from: synthetic, purpose: .author)
        #expect(await eventually { manager.lookups.runs.first { $0.id == run.id }?.state.isTerminal == true })
        guard case .answered = manager.lookups.runs.first(where: { $0.id == run.id })?.state else {
            Issue.record("precondition: the author's lookup was answered"); return
        }
        #expect(writer.jobs.isEmpty)
    }

    @Test("an answered lookup in a session with no board does not reach the writer")
    func boardlessLookupRecordsNothing() async throws {
        let writer = RecordingWriter()
        let manager = SessionManager(boardStore: try scratchStore(),
                                     lookups: LookupCoordinator(runner: Self.answeringRunner),
                                     facts: writer)

        let run = manager.lookUp("q", from: session(id: "no-board"))
        #expect(run.scope == .session(id: "no-board"), "precondition")
        #expect(await eventually { manager.lookups.runs.first { $0.id == run.id }?.state.isTerminal == true })
        #expect(writer.jobs.isEmpty)
    }
}

@Suite("SessionManager — which board a session belongs to, for a typed turn's job")
struct BoardForSessionTests {

    @Test("a board is found by its own session, then by its lookup session, and nothing else matches")
    func resolvesByBoardSessionThenLookupSession() {
        let first = Board.headless(name: "a", cwd: "/repo", agent: .claude)
        var headless = Board.headless(name: "h", cwd: "/repo", agent: .claude)
        headless.recordSession("resident-1", harness: .claude, task: nil, run: nil)
        let boards = [first, headless]

        #expect(SessionManager.boardID(forSessionID: first.sessionID, in: boards) == first.id)
        #expect(SessionManager.boardID(forSessionID: headless.sessionID, in: boards) == headless.id)
        #expect(SessionManager.boardID(forSessionID: "resident-1", in: boards) == headless.id)
        #expect(SessionManager.boardID(forSessionID: "stranger", in: boards) == nil)
        #expect(SessionManager.boardID(forSessionID: "", in: boards) == nil)
    }
}
