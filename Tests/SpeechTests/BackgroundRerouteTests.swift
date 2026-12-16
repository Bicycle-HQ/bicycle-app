import Foundation
import Testing
@testable import Decide
@testable import Work
@testable import Base
@testable import TestSupport

/// The gate-and-sink half of the owner's P-1 requirement: changing the route of work that is ALREADY RUNNING.
@Suite("Rerouting running background work")
struct BackgroundRerouteTests {

    // MARK: - Doubles

    private struct NeverAsked: ConfirmationClassifying {
        func classify(brief: String, reply: String) async throws -> ConfirmationDecision { .cancel }
    }

    /// Lock-based rather than an actor: the tests read what it recorded from outside the pipeline's
    /// isolation, the same reason `ConfirmationGateTests` keeps its own `FakeDispatcher` this shape.
    private final class RecordingDispatcher: VoiceDispatching, @unchecked Sendable {
        private let lock = NSLock()
        private var _dispatched: [String] = []
        private var _cancels: [(target: String, quietTurn: Bool)] = []
        private var _cancelOperationIDs: [UUID?] = []
        private var _reroutes: [(task: UUID?, route: BackgroundRoutePreference)] = []
        private var _rerouteOperationIDs: [UUID?] = []

        var dispatched: [String] { lock.withLock { _dispatched } }
        var cancels: [(target: String, quietTurn: Bool)] { lock.withLock { _cancels } }
        var cancelOperationIDs: [UUID?] { lock.withLock { _cancelOperationIDs } }
        var reroutes: [(task: UUID?, route: BackgroundRoutePreference)] { lock.withLock { _reroutes } }
        var rerouteOperationIDs: [UUID?] { lock.withLock { _rerouteOperationIDs } }

        func dispatch(_ confirmed: ConfirmedBrief) async throws {
            lock.withLock { _dispatched.append(confirmed.brief) }
        }

        func cancelBackgroundTask(named target: String) async throws {
            lock.withLock { _cancels.append((target, false)) }
        }

        func cancelBackgroundTask(named target: String, quietTurn: Bool) async throws {
            try await cancelBackgroundTask(named: target, quietTurn: quietTurn, operationID: nil)
        }

        func cancelBackgroundTask(named target: String, quietTurn: Bool,
                                  operationID: UUID?) async throws {
            lock.withLock {
                _cancels.append((target, quietTurn))
                _cancelOperationIDs.append(operationID)
            }
        }

        func rerouteBackgroundTask(task: UUID?, to route: BackgroundRoutePreference,
                                   operationID: UUID?) async throws {
            lock.withLock {
                _reroutes.append((task, route))
                _rerouteOperationIDs.append(operationID)
            }
        }
    }

    private static func rig() async -> (sp: ScriptedPipeline, dispatcher: RecordingDispatcher) {
        let dispatcher = RecordingDispatcher()
        let gate = ConfirmationGate(
            classifier: NeverAsked(),
            policy: .confirmWrites,
            timeoutSeconds: 0
        )
        let sp = await ScriptedPipeline.make([gate, DispatchSink(dispatcher: dispatcher)],
                                             names: ["gate", "sink"])
        return (sp, dispatcher)
    }

    private static func settle() async {
        try? await Task.sleep(nanoseconds: 150_000_000)
    }

    // MARK: - A reroute is a control, not a dispatch

    @Test("a reroute asks no confirmation and mints no dispatch")
    func rerouteNeverAsksAndNeverDispatches() async throws {
        let (sp, dispatcher) = await Self.rig()

        await sp.push(ToolCallFrame(
            name: VoiceTool.rerouteBackgroundTask.name,
            input: [:],
            userUtterance: "use codex instead"))
        await Self.settle()

        let seen = await sp.allTypes().flatMap { $0 }
        #expect(!seen.contains("ConfirmationRequestFrame"))
        #expect(!seen.contains("DispatchFrame"))
        #expect(dispatcher.dispatched.isEmpty)
        #expect(dispatcher.cancels.isEmpty, "a reroute is not a cancel; the app cancels once the new route holds")
        #expect(dispatcher.reroutes.count == 1)
    }

    /// The tool has to be REACHABLE, not merely defined: a tool the model is never shown is a tool it never calls.
    @Test("reroute_background_task is in the vocabulary and cannot start new work")
    func theToolIsInTheVocabulary() {
        #expect(VoiceTool.all.map(\.name).contains("reroute_background_task"))
        #expect(VoiceTool.rerouteBackgroundTask.schema != .brief)
        #expect(!VoiceTool.rerouteBackgroundTask.restatesUnderstanding)
        // The sentence that stops "use Claude instead" being read as a stop.
        let text = VoiceTool.rerouteBackgroundTask.description.lowercased()
        #expect(text.contains("cancel_background_task"))
        #expect(text.contains("send_to_session"))
    }

    // MARK: - Fix B: a successful cancel is not silent

    /// The obvious fix — always speak — says the same fact twice whenever the model's own sentence was
    /// "Stopping the portfolio one.", so what the app needs to know is whether anything in this turn already
    /// spoke.
    @Test("a cancel on a turn the model spoke in is not flagged quiet")
    func aSpokenTurnIsNotQuiet() async throws {
        let (sp, dispatcher) = await Self.rig()

        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "Stopping the portfolio one."))
        await sp.push(ToolCallFrame(name: VoiceTool.cancelBackgroundTask.name,
                                    input: ["task": "portfolio"],
                                    userUtterance: "stop the portfolio one"))
        await Self.settle()

        let cancel = try #require(dispatcher.cancels.first)
        #expect(cancel.quietTurn == false)
    }

    @Test("a cancel on a turn with no reply text is flagged quiet, so the app names what it stopped")
    func aSilentTurnIsQuiet() async throws {
        let (sp, dispatcher) = await Self.rig()
        let operationID = UUID(uuidString: "36E6D4D1-6B9B-4A62-8668-5626D419038B")!

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.cancelBackgroundTask.name,
                                    input: ["task": "portfolio"],
                                    userUtterance: "stop the portfolio one",
                                    operationID: operationID))
        await Self.settle()

        let cancel = try #require(dispatcher.cancels.first)
        #expect(cancel.quietTurn == true)
        #expect(dispatcher.cancelOperationIDs == [operationID])
    }

    /// The counter kept per reply, not per process: a turn that spoke must not make the NEXT turn's silent
    /// cancel look spoken.
    @Test("the reply that decides quietness is this turn's, not the last one's")
    func quietnessResetsPerReply() async throws {
        let (sp, dispatcher) = await Self.rig()

        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "Working on it."))
        await sp.push(LLMResponseEndFrame(stopReason: "end_turn"))
        await Self.settle()

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.cancelBackgroundTask.name,
                                    input: ["task": ""],
                                    userUtterance: "stop that"))
        await Self.settle()

        let cancel = try #require(dispatcher.cancels.first)
        #expect(cancel.quietTurn == true)
    }
}
