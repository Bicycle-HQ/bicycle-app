import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Decide
@testable import Work
@testable import TestSupport

// `DispatchSink` holds its dispatcher as `any VoiceDispatching`.

@Suite("dispatch disposition through the sink")
struct DispatchDispositionTests {

    private final class AlreadyInFlightDispatcher: VoiceDispatching, @unchecked Sendable {
        private let lock = NSLock()
        private var _operationID: UUID?
        var operationID: UUID? { lock.withLock { _operationID } }
        func dispatch(_ confirmed: ConfirmedBrief) async throws {}

        func dispatchDisposition(_ confirmed: ConfirmedBrief) async throws -> VoiceDispatchDisposition {
            lock.withLock { _operationID = confirmed.operationID }
            return .alreadyInFlight
        }

        func cancelBackgroundTask(named target: String) async throws {}
    }

    @Test("a new dispatch keeps its voice operation ID through gate and sink")
    func dispatchKeepsOperationID() async {
        let operationID = UUID(uuidString: "66097F80-F43B-4B77-805F-62AA31088B69")!
        let dispatcher = AlreadyInFlightDispatcher()
        let gate = ConfirmationGate(classifier: NeverAsked(), policy: .agentDecides,
                                    timeoutSeconds: 0, sleep: { _ in })
        let sp = await ScriptedPipeline.make([
            gate, DispatchSink(dispatcher: dispatcher), PassThroughProcessor()
        ])
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "check the build"], operationID: operationID))
        #expect(await waitUntil(3) { dispatcher.operationID == operationID })
    }

    private struct NeverAsked: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .confirm }
    }

    private final class ProposalRecorder: VoiceDispatching, @unchecked Sendable {
        private let lock = NSLock()
        private var _proposals: [TaskProposal?] = []
        var proposals: [TaskProposal?] { lock.withLock { _proposals } }
        func dispatch(_ confirmed: ConfirmedBrief) async throws {}
        func dispatchDisposition(_ confirmed: ConfirmedBrief) async throws -> VoiceDispatchDisposition {
            lock.withLock { _proposals.append(confirmed.taskProposal) }
            return .sentToOpenTask
        }
    }

    /// Under "confirm everything" a yes to running work is not new work, and asking "shall I send it?" about
    /// a yes would ask twice.
    @Test("confirmEverything releases a task event without asking, and the proposal reaches the dispatcher")
    func confirmEverythingReleasesTaskEvents() async {
        let dispatcher = ProposalRecorder()
        let gate = ConfirmationGate(classifier: NeverAsked(), policy: .confirmEverything,
                                    timeoutSeconds: 0, sleep: { _ in })
        let sp = await ScriptedPipeline.make([gate, DispatchSink(dispatcher: dispatcher), PassThroughProcessor()])
        let input = TaskEvent.dispatchInput(brief: "For now, yes.", understood: "u",
                                            utterance: "For now, yes.", proposal: .confirm)
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: input))
        #expect(await waitUntil(3) { dispatcher.proposals == [.confirm] })
        await sp.settle()
        #expect(!(await sp.frames(at: 2)).contains { $0 is ConfirmationRequestFrame }, "the gate asked about a yes")
    }

    @Test("a dispatcher that reports .alreadyInFlight is heard through `any VoiceDispatching`")
    func alreadyInFlightReachesTheSink() async {
        let dispatcher = AlreadyInFlightDispatcher()
        let sink = DispatchSink(dispatcher: dispatcher as any VoiceDispatching)
        let gate = ConfirmationGate(
            classifier: NeverAsked(),
            policy: .agentDecides,
            timeoutSeconds: 0,
            sleep: { _ in }
        )
        let sp = await ScriptedPipeline.make(
            [gate, sink, PassThroughProcessor()],
            names: ["gate", "sink", "tail"]
        )

        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "who calls ProcessRunner"]))
        _ = await waitUntil(3) {
            await sp.frames(at: 2).contains { $0 is OutcomeFrame }
        }
        await sp.settle()

        let outcomes = await sp.frames(at: 2).compactMap { ($0 as? OutcomeFrame)?.outcome }
        #expect(outcomes.contains { outcome in
            if case .continuingExistingResearch = outcome { return true }
            return false
        }, "the sink reported \(outcomes) — the extension default won over the conformance")
    }
}
