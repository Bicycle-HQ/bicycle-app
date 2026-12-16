import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

// "Anything that is dispatched to background agents should be shown in
// Activity" (the owner, 2026-08-31). Three lanes wrote nothing:
//
//   1. A VOICE dispatch over the socket — `dispatchVoiceBrief` — traced and
//      tracked, but never appended a row. Only typed sends and headless sends
//      did, so a brief confirmed by voice went out invisibly.
//   2. Lookups, deliberately, at first. Overridden: a lookup IS a background
//      agent, and the pane that answers "did anything go out?" said no.
//   3. Anything sent before the last quit. The Working row rehydrates from
//      the journal and Activity did not, so a relaunch mid-task showed work
//      in flight above an empty list — which reads as a bug, and was read as
//      one during v49.

/// Hands back a pre-seeded open set, the way the real journal does after a
/// crash between "sent" and "finished".
private final class SeededDispatchLedger: DispatchLedger, @unchecked Sendable {
    var seeded: [String: [PendingDispatch]] = [:]
    func recordSent(_ scope: ConversationScope, dispatch: PendingDispatch) throws {}
    func recordCorrelated(_ scope: ConversationScope, token: String, cardID: UUID, promptID: String, window: TurnWindow) throws {}
    func recordAbandoned(_ scope: ConversationScope, token: String, reason: String) throws {}
    func openDispatches() throws -> [String: [PendingDispatch]] { seeded }
}

private final class SeededLookupLedger: LookupLedger, @unchecked Sendable {
    var open: [OpenLookup] = []
    func recordStarted(_ scope: ConversationScope, runID: UUID, brief: String, cwd: String, parentSessionID: String?, verb: LookupVerb) throws {}
    func recordAnswered(_ scope: ConversationScope, runID: UUID, answer: LookupAnswer) throws {}
    func recordFailed(_ scope: ConversationScope, runID: UUID, reason: String) throws {}
    func recordCancelled(_ scope: ConversationScope, runID: UUID) throws {}
    func openLookups() throws -> [OpenLookup] { open }
}

/// A runner the test releases by hand, so a started run is observably running
/// rather than racing its own completion.
private final class HeldRunner: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    var result: Result<LookupAnswer, LookupFailure> = .success(.init(spoken: "s", detail: "d"))

    var closure: LookupCoordinator.Runner {
        { [self] _, _, _, _, _, _ in
            gate.wait()
            return result
        }
    }
    func release(_ times: Int = 1) { for _ in 0..<times { gate.signal() } }
}

@MainActor
@Suite("SessionManager — every dispatch is an Activity row")
struct SessionManagerActivityTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-activity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    private func discovered(id: String, cwd: String = "/repo", pid: Int32 = 4242) -> AgentSession {
        let json = """
        [{"pid":\(pid),"cwd":"\(cwd)","kind":"interactive","sessionId":"\(id)","name":"scooter","status":"idle"}]
        """
        return try! JSONDecoder().decode([AgentSession].self, from: Data(json.utf8)).first!
    }

    private func manager(dispatchLedger: DispatchLedger? = nil,
                         lookups: LookupCoordinator? = nil) throws -> SessionManager {
        let manager = SessionManager(boardStore: try scratchStore(),
                                     dispatchLedger: dispatchLedger, lookups: lookups)
        manager.hookStatusProbe = { .installed }
        return manager
    }

    private func entry(_ manager: SessionManager, titled title: String) -> SessionManager.LogEntry? {
        manager.log.first { $0.title == title }
    }

    // MARK: - 2. Lookups
    //
    // The row titles stopped saying "Lookup" on 2026-09-20 (19ac8911): one
    // background lane serves questions and work alike, so a person reads
    // "Sent to Claude", "Task completed", "Background task failed/cancelled".

    @Test("starting a lookup appends a sent row naming the tool and the question")
    func lookupStartAppendsSentRow() throws {
        let runner = HeldRunner()
        let manager = try manager(lookups: LookupCoordinator(runner: runner.closure))
        defer { runner.release(2) }

        manager.lookUp("which files call ProcessRunner?", verb: .claude,
                       from: discovered(id: "main-1"))

        guard let row = manager.log.first(where: { $0.title.hasPrefix("Sent to") }) else {
            Issue.record("no lookup .sent row: \(manager.log.map(\.title))"); return
        }
        #expect(row.kind == .sent)
        #expect(row.title.contains("Claude"))
        #expect(row.title.contains("which files call ProcessRunner?"))

        manager.lookUp("summarise the diff", verb: .codex, from: discovered(id: "main-1"))
        #expect(manager.log.first?.title == "Sent to Codex — summarise the diff")
    }

    @Test("a lookup that fails appends a failure row carrying the spoken reason")
    func lookupFailureAppendsFailureRow() async throws {
        let runner = HeldRunner()
        runner.result = .failure(.launchFailed("no claude on PATH"))
        let manager = try manager(lookups: LookupCoordinator(runner: runner.closure))

        manager.lookUp("q", from: discovered(id: "main-1"))
        runner.release()

        #expect(await eventually { entry(manager, titled: "Background task failed") != nil },
                "a lookup that never ran must not vanish: \(manager.log.map(\.title))")
        #expect(entry(manager, titled: "Background task failed")?.kind == .failure)
        #expect(entry(manager, titled: "Background task failed")?.detail.isEmpty == false)
    }

    @Test("a lookup that answers appends a finished row carrying what it will say")
    func lookupAnsweredAppendsFinishedRow() async throws {
        let runner = HeldRunner()
        runner.result = .success(.init(spoken: "Four files call it.", detail: "…"))
        let manager = try manager(lookups: LookupCoordinator(runner: runner.closure))

        manager.lookUp("who calls it?", from: discovered(id: "main-1"))
        runner.release()

        #expect(await eventually { manager.log.contains { $0.title.hasPrefix("Task completed") } },
                "the answer came back and Activity said nothing: \(manager.log.map(\.title))")
        guard let row = manager.log.first(where: { $0.title.hasPrefix("Task completed") }) else { return }
        #expect(row.kind == .finished)
        #expect(row.title.contains("Four files call it."))
    }

    @Test("a cancelled lookup says so rather than leaving its sent row unanswered")
    func lookupCancelledAppendsRow() throws {
        let runner = HeldRunner()
        let manager = try manager(lookups: LookupCoordinator(runner: runner.closure))
        defer { runner.release() }

        let run = manager.lookUp("q", from: discovered(id: "main-1"))
        manager.lookups.cancel(run.id)

        #expect(entry(manager, titled: "Background task cancelled")?.kind == .info,
                "log: \(manager.log.map(\.title))")
    }

    // MARK: - 3. What was already in flight when Canvas started

    @Test("a dispatch rehydrated from the journal gets a row marked as pre-launch")
    func openDispatchIsSeededIntoActivity() throws {
        let ledger = SeededDispatchLedger()
        ledger.seeded = ["main-1": [PendingDispatch(brief: "add a hello.txt containing hi",
                                                    token: "t1", dispatchedAt: Date(),
                                                    transcriptOffset: 0)]]
        let manager = try manager(dispatchLedger: ledger)

        guard let row = manager.log.first(where: { $0.title.contains("before this launch") }) else {
            Issue.record("Working row rehydrates and Activity did not: \(manager.log.map(\.title))")
            return
        }
        #expect(row.kind == .sent)
        #expect(row.detail.contains("add a hello.txt containing hi"))
        #expect(row.title.lowercased().contains("awaiting"),
                "a pre-launch row must not read as a new send")
    }

    @Test("a lookup the last launch left open gets a failure row naming the restart")
    func orphanedLookupIsSeededIntoActivity() throws {
        let ledger = SeededLookupLedger()
        ledger.open = [OpenLookup(runID: UUID(), sessionID: "main-1", boardID: nil,
                                  brief: "what changed in the parser?", cwd: "/repo",
                                  parentSessionID: nil, verb: .claude, startedAt: Date())]
        let manager = try manager(lookups: LookupCoordinator(ledger: ledger,
                                                             runner: HeldRunner().closure))

        guard let row = manager.log.first(where: { $0.kind == .failure }) else {
            Issue.record("an orphaned lookup left no trace: \(manager.log.map(\.title))"); return
        }
        #expect(row.detail.contains(LookupCoordinator.restartReason))
        #expect(row.detail.contains("what changed in the parser?"))
    }

    // MARK: - 4. The list cannot grow forever

    @Test("the Activity log is capped — the oldest rows are the ones dropped")
    func logIsCapped() throws {
        let manager = try manager()
        for i in 0..<(SessionManager.maxLogEntries + 50) {
            manager.noteStartupIssue("row \(i)", "d")
        }
        #expect(manager.log.count == SessionManager.maxLogEntries)
        #expect(manager.log.first?.title == "row \(SessionManager.maxLogEntries + 49)",
                "newest first")
        #expect(!manager.log.contains { $0.title == "row 0" }, "the oldest is what goes")
    }

    /// Polls on the main actor — the coordinator finishes a run by hopping
    /// back to it, so the row cannot be asserted synchronously.
    private func eventually(_ seconds: TimeInterval = 5,
                            _ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }
}
