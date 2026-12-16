import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import TestSupport

// VOI-232: the author's `onComplete`/`onFailed` closures became an observer
// list (`IslandOutcomes`). Each observer is told synchronously, at the point
// the closure was called: after the `authoring finish` trace line and the job
// state change, before `author`'s task ends.

/// One call an observer received, with what was true at that moment.
private struct HeardOutcome {
    let observer: String
    let outcome: IslandOutcome
    /// Every trace line written before the observer was called.
    let seen: [String]
    var lastTrace: String? { seen.last }
    /// The job's state as the coordinator held it when the observer ran.
    let jobState: AuthoringCoordinator.State?
}

@MainActor
private final class HeardLog {
    var calls: [HeardOutcome] = []
}

@MainActor
private final class Recorder: IslandOutcomeObserver {
    let name: String
    let log: HeardLog
    let traces: TraceLog
    weak var subject: AuthoringCoordinator?
    init(_ name: String, log: HeardLog, traces: TraceLog) {
        self.name = name
        self.log = log
        self.traces = traces
    }
    func islandOutcome(_ outcome: IslandOutcome) {
        log.calls.append(HeardOutcome(
            observer: name, outcome: outcome, seen: traces.lines,
            jobState: subject?.jobs.first?.state))
    }
}

@MainActor
private func makeBoard(_ boardID: UUID) -> (CanvasCoordinatorRegistry, BoardCanvasCoordinator) {
    let coordinator = BoardCanvasCoordinator(
        boardID: boardID, sessionID: "sess-1", events: [],
        appendEvent: { _ in }, narrationSink: { _ in }, sendToPage: { _, _ in })
    let registry = CanvasCoordinatorRegistry()
    registry.register(coordinator, for: boardID)
    // The registry holds the coordinator weakly; the test keeps it.
    return (registry, coordinator)
}

private func runner(
    _ result: Result<AuthoringRunner.Outcome, AuthoringRunner.Failure>
) -> AuthoringCoordinator.Runner {
    { _, _, _, onChunk in
        onChunk("root = ")
        await Task.yield()
        return result
    }
}

@Suite("IslandOutcomes")
struct IslandOutcomesTests {
    private static let outcome = AuthoringRunner.Outcome(
        text: "root = Card([h])\nh = CardHeader(\"Cold start\", \"Why it is slow\")",
        spoken: "The explanation is on the canvas.",
        stopReason: "end_turn")

    @Test("an authored job's landing reaches two observers once each, in order, at the moment it lands")
    @MainActor
    func landingReachesTwoObservers() async {
        let boardID = UUID()
        let (registry, board) = makeBoard(boardID)
        defer { withExtendedLifetime(board) {} }
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: runner(.success(Self.outcome)))
        subject.trace = { traces.accept($0) }
        let log = HeardLog()
        let first = Recorder("first", log: log, traces: traces)
        let second = Recorder("second", log: log, traces: traces)
        first.subject = subject
        second.subject = subject
        subject.addObserver(first)
        subject.addObserver(second)

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Cold start", parentIslandID: nil, anchor: nil)
        #expect(job != nil)
        await subject.wait(for: job!.id)

        withExtendedLifetime((first, second)) {}
        #expect(log.calls.map(\.observer) == ["first", "second"])
        for call in log.calls {
            guard case let .landed(landing) = call.outcome else {
                Issue.record("expected .landed, got \(call.outcome)")
                continue
            }
            #expect(landing.job.id == job!.id)
            #expect(landing.outcome == Self.outcome)
            // Synchronous, where `onComplete` was called: the job is already
            // complete, and the last two lines traced are the finish line and
            // the new island's first show (`contentShown`), which ran
            // between them before VOI-232 too.
            #expect(call.jobState == .complete(spoken: Self.outcome.spoken))
            #expect(call.seen.count >= 2)
            let tail = Array(call.seen.suffix(2))
            #expect(tail.first?.hasPrefix("authoring finish id=") == true, "traces: \(call.seen)")
            #expect(tail.first?.contains("failed=false") == true)
            #expect(tail.last?.hasPrefix("authoring show new island id=") == true, "traces: \(call.seen)")
        }
    }

    @Test("a failed job reaches every observer once, after its finish line")
    @MainActor
    func failureReachesObservers() async {
        let boardID = UUID()
        let (registry, board) = makeBoard(boardID)
        defer { withExtendedLifetime(board) {} }
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: runner(.failure(.http(status: 429, body: "slow down"))))
        subject.trace = { traces.accept($0) }
        let log = HeardLog()
        let first = Recorder("first", log: log, traces: traces)
        let second = Recorder("second", log: log, traces: traces)
        subject.addObserver(first)
        subject.addObserver(second)

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Doomed", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        withExtendedLifetime((first, second)) {}
        #expect(log.calls.map(\.observer) == ["first", "second"])
        for call in log.calls {
            guard case let .failed(failure) = call.outcome else {
                Issue.record("expected .failed, got \(call.outcome)")
                continue
            }
            #expect(failure.job.id == job!.id)
            #expect(failure.reason.contains("429"))
            #expect(call.lastTrace?.hasPrefix("authoring finish id=") == true)
            #expect(call.lastTrace?.contains("failed=true") == true)
        }
    }

    @Test("observers are held weakly: one that has gone away is skipped")
    @MainActor
    func observersAreWeak() async {
        let boardID = UUID()
        let (registry, board) = makeBoard(boardID)
        defer { withExtendedLifetime(board) {} }
        let traces = TraceLog()
        let subject = AuthoringCoordinator(
            registry: registry,
            credential: { VoiceCredential(kind: .chatGPTSubscription, token: "") },
            systemPrompt: "SYSTEM", model: { "claude-sonnet-5" }, enabled: { true },
            runner: runner(.success(Self.outcome)))
        let log = HeardLog()
        let kept = Recorder("kept", log: log, traces: traces)
        do {
            let dropped = Recorder("dropped", log: log, traces: traces)
            subject.addObserver(dropped)
        }
        subject.addObserver(kept)

        let job = subject.author(
            boardID: boardID, source: .lookup(brief: "b", detail: "d", facts: "[]", terms: []),
            title: "Weak", parentIslandID: nil, anchor: nil)
        await subject.wait(for: job!.id)

        withExtendedLifetime(kept) {}
        #expect(log.calls.map(\.observer) == ["kept"])
    }
}
