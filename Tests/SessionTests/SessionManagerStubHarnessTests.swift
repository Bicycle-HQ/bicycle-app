import Foundation
import Testing
@testable import Base
@testable import Work
@testable import TestSupport

// VOI-190 T11: a third harness reaches a headless board through
// `SessionManager` and `LookupCoordinator` by being registered, with no
// change to either. The registry holds the two shipped adapters and the
// in-process stub; the managers build their own coordinator from it.

@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

@MainActor
@Suite("SessionManager — a registered third harness")
struct SessionManagerStubHarnessTests {

    private func scratchStore() throws -> BoardStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-stub-harness-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return BoardStore(directory: dir)
    }

    /// Claude and Codex point at executables that do not exist, so a brief
    /// that reached either fails as `binaryNotFound` and cannot be mistaken
    /// for the stub's answer or for `harnessUnavailable`.
    private func registry(_ recorder: StubHarness.Recorder) -> HarnessRegistry {
        let nowhere = "/nonexistent/stub-harness-tests/bin"
        return HarnessRegistry([
            ClaudeHarness(base: LookupRunner.Options(candidateBinaries: [nowhere])),
            CodexHarness(base: CodexRunner.Options(candidateBinaries: [nowhere])),
            StubHarness(recorder: recorder),
        ], default: .claude)
    }

    private func manager(store: BoardStore, registry: HarnessRegistry) -> SessionManager {
        let manager = SessionManager(boardStore: store, registry: registry)
        manager.hookStatusProbe = { .installed }
        return manager
    }

    private func finished(_ manager: SessionManager, _ runID: UUID) async -> WorkRun? {
        _ = await eventually { manager.lookups.runs.first { $0.id == runID }?.state.isTerminal == true }
        return manager.lookups.runs.first { $0.id == runID }
    }

    @Test("a stub board saves, reloads, dispatches to the stub, stores its continuation and resumes it")
    func stubBoardEndToEnd() async throws {
        let store = try scratchStore()
        let recorder = StubHarness.Recorder()
        let registry = registry(recorder)

        // Created on one manager, read back by another from the same store.
        let created = manager(store: store, registry: registry)
            .createBoard(name: "stub board", cwd: "/repo/stub",
                         target: .headless(agent: StubHarness.id, sessionID: UUID()))
        let reloaded = manager(store: store, registry: registry)
        let board = try #require(reloaded.boards.first { $0.id == created.id }, "the stub board did not reload")
        guard case .headless(agent: StubHarness.id, _) = board.target else {
            Issue.record("the reloaded board's agent is \(board.target), not the stub")
            return
        }
        let session = try #require(reloaded.session(for: board))
        #expect(reloaded.lookupVerb(forSessionID: session.sessionID) == StubHarness.id)

        // First brief: nothing stored, so nothing is resumed.
        reloaded.run(BoardJob(boardID: board.id, words: ["first stub brief"]))
        let first = try #require(reloaded.lookups.runs.last)
        #expect(first.verb == StubHarness.id)
        let firstRun = await finished(reloaded, first.id)
        guard case let .answered(answer)? = firstRun?.state else {
            Issue.record("first stub run did not answer: \(String(describing: firstRun?.state))")
            return
        }
        #expect(answer.sessionID == StubHarness.continuationID(1))
        #expect(recorder.calls.count == 1)
        // Owner's ruling, 2026-11-25: the deck line is in the agent's
        // standing instructions, not in the brief.
        #expect(recorder.calls.first?.request.brief.contains("first stub brief") == true)
        #expect(recorder.calls.first?.request.resumeID == nil)
        #expect(recorder.calls.first?.request.verb == StubHarness.id)

        // The learned continuation is on the board, in memory and on disk.
        #expect(await eventually {
            reloaded.boards.first { $0.id == created.id }?.sessions?.last?.id
                == StubHarness.continuationID(1)
        })
        let onDisk = try store.loadAll().first { $0.id == created.id }
        #expect(onDisk?.sessions?.last?.id == StubHarness.continuationID(1))

        // A second brief on the same board resumes the board's session.
        _ = reloaded.lookUp("second stub brief", verb: StubHarness.id, from: session)
        let second = try #require(reloaded.lookups.runs.last)
        #expect(second.id != first.id)
        _ = await finished(reloaded, second.id)
        #expect(recorder.calls.count == 2)
        #expect(recorder.calls.last?.request.resumeID == StubHarness.continuationID(1))

        // And a third manager, from disk alone, would resume the newer one.
        let third = manager(store: store, registry: registry)
        #expect(third.boards.first { $0.id == created.id }?.sessions?.last?.id
                == StubHarness.continuationID(2))
    }

    @Test("a board on an unregistered harness fails with harnessUnavailable instead of running Claude")
    func unregisteredHarnessFailsCleanly() async throws {
        let store = try scratchStore()
        let recorder = StubHarness.Recorder()
        let ghost = HarnessID("ghost")
        let manager = manager(store: store, registry: registry(recorder))
        let board = manager.createBoard(name: "ghost board", cwd: "/repo/ghost",
                                        target: .headless(agent: ghost, sessionID: UUID()))
        let session = try #require(manager.session(for: board))

        manager.run(BoardJob(boardID: board.id, words: ["who answers this?"]))
        let run = try #require(manager.lookups.runs.last)
        #expect(run.verb == ghost, "the brief was rerouted to \(run.verb.rawValue)")
        let finished = await finished(manager, run.id)

        #expect(finished?.state == .failed(LookupFailure.harnessUnavailable(ghost).spokenReason))
        #expect(finished?.state != .failed(LookupFailure.binaryNotFound(.claude).spokenReason),
                "Claude was run for a harness nobody registered")
        #expect(recorder.calls.isEmpty)
        #expect(manager.boards.first { $0.id == board.id }?.sessions == nil)
    }
}
