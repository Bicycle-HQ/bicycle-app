import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work
@testable import TestSupport

// T11: what every harness adapter promises, checked against every adapter the app registers plus an in-process stub.

/// Every harness under contract: the app's own, then the stub.
private let contractIDs: [HarnessID] = HarnessRegistry.current.ids + [StubHarness.id]

/// A fresh adapter for `id`.
private func adapter(for id: HarnessID, executableMissing: Bool = false,
                     recorder: StubHarness.Recorder = .init()) -> (any HarnessAdapter)? {
    let nowhere = "/nonexistent/harness-contract-\(UUID().uuidString)/bin"
    switch id {
    case .claude:
        return executableMissing
            ? ClaudeHarness(base: LookupRunner.Options(candidateBinaries: [nowhere]))
            : ClaudeHarness()
    case .codex:
        return executableMissing
            ? CodexHarness(base: CodexRunner.Options(candidateBinaries: [nowhere]))
            : CodexHarness()
    case .opencode:
        return OpenCodeHarness(binaryOverride: executableMissing ? nowhere : nil)
    case .pi:
        return PiHarness(binaryOverride: executableMissing ? nowhere : nil)
    case .cursor:
        return executableMissing
            ? CursorHarness(base: CursorRunner.Options(candidateBinaries: [nowhere]))
            : CursorHarness()
    case StubHarness.id:
        return StubHarness(recorder: recorder, mode: executableMissing ? .executableMissing : .answer)
    default:
        return nil
    }
}

private func request(for id: HarnessID, resumeID: String? = nil) -> LookupRequest {
    LookupRequest(runID: UUID(), brief: "what calls ProcessRunner?",
                         cwd: FileManager.default.temporaryDirectory.path,
                         parentSessionID: nil, resumeID: resumeID, verb: id)
}

/// Counts calls to a permission handler from whatever thread made them.
private final class PermissionCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }

    private func increment() { lock.lock(); count += 1; lock.unlock() }

    var handler: AgentConversation.PermissionHandler {
        { [self] _ in
            increment()
            return .deny(reason: "contract test")
        }
    }
}

@MainActor
private func eventually(_ seconds: TimeInterval = 5, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 20_000_000)
    }
    return condition()
}

@Suite("Harness adapter contract")
struct HarnessContractTests {

    @Test("every registered harness has a contract fixture", arguments: contractIDs)
    func everyHarnessHasAFixture(id: HarnessID) {
        #expect(adapter(for: id) != nil, "no contract fixture for harness \(id.rawValue)")
        #expect(adapter(for: id)?.id == id)
    }

    @Test("a missing executable is reported as binaryNotFound for that harness", arguments: contractIDs)
    func missingExecutableIsUnavailable(id: HarnessID) throws {
        let harness = try #require(adapter(for: id, executableMissing: true))
        #expect(harness.executablePath() == nil, "\(id.rawValue) claims an executable at a path that does not exist")
        let result = harness.run(request(for: id), settings: harness.defaultRunSettings, cancellation: nil,
                                 permissionHandler: nil, onActivity: nil, onRawEvent: nil)
        #expect(result == .failure(.binaryNotFound(id)))
    }

    @Test("settings(from:) fills governance only when the harness has governance", arguments: contractIDs)
    func governanceFollowsCapabilities(id: HarnessID) throws {
        let harness = try #require(adapter(for: id))
        let choice = DispatchChoice(model: "contract-model", effort: .high,
                                    permissionMode: .plan, codexSandbox: .readOnly)
        let settings = harness.settings(from: choice)
        switch harness.capabilities.governance {
        case .none:
            #expect(settings.governance == nil, "\(id.rawValue) has no governance but sent \(settings.governance ?? "")")
        case .permissionMode:
            #expect(settings.governance == BackgroundPermissionMode.plan.flagValue)
        case .sandbox:
            // Each sandbox harness spells read-only its own way (Codex the flag value, Cursor the raw value,
            // 7ae52890); its own `readOnlyGovernance` is the spelling.
            #expect(settings.governance == harness.readOnlyGovernance)
        }
        if !harness.capabilities.modelSelection {
            #expect(settings.model == nil, "\(id.rawValue) has no model selection but sent a model")
        }
    }

    @Test("a harness without interactive approvals never calls a permission handler", arguments: contractIDs)
    func noApprovalsNoHandlerCalls(id: HarnessID) throws {
        let probe = try #require(adapter(for: id))
        guard !probe.capabilities.interactiveApprovals else { return }
        // A real CLI is only run in its missing-executable state; the stub answers in-process.
        let harness = try #require(adapter(for: id, executableMissing: id != StubHarness.id))
        let calls = PermissionCalls()
        _ = harness.run(request(for: id), settings: harness.defaultRunSettings, cancellation: nil,
                        permissionHandler: calls.handler, onActivity: nil, onRawEvent: nil)
        #expect(calls.value == 0)
    }

    @Test("displayName is non-empty and an unregistered id falls back to its raw value", arguments: contractIDs)
    func displayNames(id: HarnessID) throws {
        let harness = try #require(adapter(for: id))
        #expect(!harness.displayName.isEmpty)
        let registry = HarnessRegistry([harness], default: harness.id)
        #expect(registry.displayName(for: id) == harness.displayName)
        let unregistered = HarnessID(rawValue: "not-registered-\(id.rawValue)")
        #expect(registry.displayName(for: unregistered) == unregistered.rawValue)
        #expect(registry.resolve(unregistered.rawValue) == nil)
    }

    // MARK: - The stub through LookupCoordinator

    @MainActor
    @Test("the stub answers through LookupCoordinator and its continuation is reported")
    func stubAnswersThroughCoordinator() async throws {
        let recorder = StubHarness.Recorder()
        let registry = HarnessRegistry([StubHarness(recorder: recorder)], default: StubHarness.id)
        let coordinator = LookupCoordinator(registry: registry)
        var learned: [String] = []
        coordinator.onSessionKnown = { _, id in learned.append(id) }

        let run = coordinator.start(brief: "stub question", cwd: "/repo", parentSessionID: nil,
                                    scope: .session(id: "main"), verb: StubHarness.id)
        #expect(run.verb == StubHarness.id)
        #expect(run.resumeModel == .learnedAfterRun)
        #expect(await eventually { coordinator.runs.first?.state.isTerminal == true })

        guard case let .answered(answer) = coordinator.runs.first?.state else {
            Issue.record("stub run did not answer: \(String(describing: coordinator.runs.first?.state))")
            return
        }
        #expect(answer.spoken == "stub answer")
        #expect(answer.sessionID == StubHarness.continuationID(1))
        #expect(learned == [StubHarness.continuationID(1)])
        #expect(recorder.calls.map(\.request.brief) == ["stub question"])
    }

    @MainActor
    @Test("cancelling a stub run through LookupCoordinator ends it as cancelled")
    func stubCancelsThroughCoordinator() async throws {
        let recorder = StubHarness.Recorder()
        defer { recorder.release() }
        let registry = HarnessRegistry([StubHarness(recorder: recorder, mode: .held)], default: StubHarness.id)
        let coordinator = LookupCoordinator(registry: registry)
        var learned: [String] = []
        coordinator.onSessionKnown = { _, id in learned.append(id) }

        let run = coordinator.start(brief: "long stub job", cwd: "/repo", parentSessionID: nil,
                                    scope: .session(id: "main"), verb: StubHarness.id)
        #expect(await eventually { recorder.calls.count == 1 }, "the stub was never handed the run")
        coordinator.cancel(run.id)

        #expect(await eventually { coordinator.runs.first?.state == .cancelled })
        #expect(learned.isEmpty, "a cancelled run has no continuation to store")
    }

    /// `HarnessCapabilities.interactiveApprovals` says a handler is passed only to a harness that asks mid-run.
    @MainActor
    @Test("the coordinator passes no permission handler to a harness without interactive approvals")
    func coordinatorWithholdsHandlerFromStub() async throws {
        let recorder = StubHarness.Recorder()
        let registry = HarnessRegistry([StubHarness(recorder: recorder)], default: StubHarness.id)
        let coordinator = LookupCoordinator(registry: registry)
        let calls = PermissionCalls()
        coordinator.permissionHandler = { _ in calls.handler }

        _ = coordinator.start(brief: "stub permissions", cwd: "/repo", parentSessionID: nil,
                              scope: .session(id: "main"), verb: StubHarness.id)
        #expect(await eventually { coordinator.runs.first?.state.isTerminal == true })

        let call = try #require(recorder.calls.first)
        #expect(!call.receivedPermissionHandler)
        #expect(calls.value == 0)
    }

    /// The other side of the same rule: a harness that asks mid-run (Claude's `interactiveApprovals`) is
    /// still handed the coordinator's handler.
    @MainActor
    @Test("the coordinator passes the permission handler to a harness with interactive approvals")
    func coordinatorPassesHandlerToApprovingHarness() async throws {
        let recorder = StubHarness.Recorder()
        let registry = HarnessRegistry([StubHarness(recorder: recorder, interactiveApprovals: true)],
                                       default: StubHarness.id)
        let coordinator = LookupCoordinator(registry: registry)
        let calls = PermissionCalls()
        coordinator.permissionHandler = { _ in calls.handler }

        _ = coordinator.start(brief: "stub permissions", cwd: "/repo", parentSessionID: nil,
                              scope: .session(id: "main"), verb: StubHarness.id)
        #expect(await eventually { coordinator.runs.first?.state.isTerminal == true })

        let call = try #require(recorder.calls.first)
        #expect(call.receivedPermissionHandler)
    }
}
