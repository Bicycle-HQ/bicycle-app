import Testing
import Foundation
@testable import Base
@testable import Compose
@testable import TestSupport

// While `ConfirmationGate` held a question, one spoken sentence was acted on twice: the gate read it as the
// answer, and `UserContextAggregator` ALSO built an `LLMRequestFrame` out of it, so the model answered it as
// a fresh turn on top of the question still being held.
struct ReplyWhileAskingTests {

    /// The gate's pending state as the aggregator reads it — a closure, so this suite does not have to build
    /// a whole `ConfirmationGate` to say "a question is open downstream".
    actor PendingFlag {
        private(set) var isPending: Bool
        init(_ isPending: Bool) { self.isPending = isPending }
        func set(_ value: Bool) { isPending = value }
    }

    static func rig(pending: PendingFlag) async -> ScriptedPipeline {
        let aggregator = UserContextAggregator(
            store: ConversationHistoryStore(),
            confirmationPending: { await pending.isPending }
        )
        return await ScriptedPipeline.make([aggregator, PassThroughProcessor()],
                                           names: ["userContext", "tail"])
    }

    static func requests(_ sp: ScriptedPipeline) async -> [LLMRequestFrame] {
        await sp.frames(at: 1).compactMap { $0 as? LLMRequestFrame }
    }

    @Test("a transcript that arrives while a question is open starts no model turn")
    func aReplyWhileAskingStartsNoTurn() async {
        let pending = PendingFlag(true)
        let sp = await Self.rig(pending: pending)

        await sp.push(TranscriptionFrame(text: "also dispatch a codex agent"))
        await sp.settle()

        let requests = await Self.requests(sp)
        #expect(requests.isEmpty,
                "the gate is already reading this sentence; a second reader answers the question twice")
    }

    @Test("the transcript itself still travels to the gate")
    func theTranscriptStillTravels() async {
        let pending = PendingFlag(true)
        let sp = await Self.rig(pending: pending)

        await sp.push(TranscriptionFrame(text: "also dispatch a codex agent"))
        await sp.settle()

        let transcripts = await sp.frames(at: 1).compactMap { ($0 as? TranscriptionFrame)?.text }
        #expect(transcripts == ["also dispatch a codex agent"],
                "suppressing the turn must not suppress the reply — the gate is downstream of here")
    }

    @Test("with no question open the same sentence is an ordinary turn")
    func withNoQuestionOpenTheTurnRuns() async {
        let pending = PendingFlag(false)
        let sp = await Self.rig(pending: pending)

        await sp.push(TranscriptionFrame(text: "also dispatch a codex agent"))
        await sp.settle()

        let requests = await Self.requests(sp)
        #expect(requests.count == 1)
    }

    /// The hand-back, from the aggregator's side: the gate re-pushes the held request upstream as a spoken
    /// `UserTurnFrame`, and by then the question has closed.
    @Test("a request handed back after the question closes becomes a turn")
    func aHandedBackRequestBecomesATurn() async {
        let pending = PendingFlag(true)
        let sp = await Self.rig(pending: pending)

        await sp.push(TranscriptionFrame(text: "also dispatch a codex agent"))
        await sp.settle()
        await pending.set(false)
        await sp.push(UserTurnFrame(text: "also dispatch a codex agent", context: nil, source: .speech))
        await sp.settle()

        let requests = await Self.requests(sp)
        #expect(requests.count == 1, "exactly once — the held sentence must not arrive twice")
        #expect(requests.first?.userUtterance == "also dispatch a codex agent")
    }
}
