import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import Work
@testable import TestSupport

// Canvas asked a question, the person answered, and the recogniser returned an empty final — twice, in the
// owner's session — and the pipeline said nothing at all.
struct UnheardReplyTests {

    /// The gate's pending state, as the aggregator reads it: a closure, so this suite does not have to build
    /// a whole `ConfirmationGate` to say "a question is open downstream".
    actor PendingFlag {
        private(set) var isPending: Bool
        init(_ isPending: Bool) { self.isPending = isPending }
        func set(_ value: Bool) { isPending = value }
    }

    static let unheard = "I didn't catch that."

    static func rig(pending: PendingFlag? = nil) async -> ScriptedPipeline {
        let store = ConversationHistoryStore()
        var pendingRead: (@Sendable () async -> Bool)?
        if let pending { pendingRead = { await pending.isPending } }
        let replies = SpokenReplyHistory(store: store)
        let aggregator = AssistantContextAggregator(
            replies: replies,
            confirmationPending: pendingRead
        )
        return await ScriptedPipeline.make([aggregator, PlaybackReports(replies)],
                                           names: ["assistantContext", "tail"])
    }

    /// One whole reply, generated and then actually spoken.
    static func speak(_ text: String, through rig: ScriptedPipeline) async {
        await rig.push(LLMTextFrame(delta: text))
        await rig.push(SpokenTextFrame(text: text))
        await rig.push(TTSStoppedFrame())
    }

    static func unheardCount(_ rig: ScriptedPipeline) async -> Int {
        await rig.frames(at: 1)
            .compactMap { $0 as? TTSTextFrame }
            .filter { $0.chunk.text == Self.unheard }
            .count
    }

    // MARK: - The rule

    @Test("an empty answer to a question is answered out loud, once")
    func anEmptyAnswerToAQuestionIsNoticed() async {
        let rig = await Self.rig()
        await Self.speak("You want PR 22 merged into develop. Shall I go ahead and merge it now?", through: rig)

        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 1)
    }

    /// The second empty final stays silent, deliberately.
    @Test("a second empty answer to the same question stays silent")
    func theSecondEmptyAnswerIsSilent() async {
        let rig = await Self.rig()
        await Self.speak("Shall I go ahead and merge it now?", through: rig)

        await rig.push(OutcomeFrame(outcome: .idle))
        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 1, "once per question, not once per silence")
    }

    @Test("a new question re-arms it")
    func aNewQuestionReArmsIt() async {
        let rig = await Self.rig()
        await Self.speak("Shall I go ahead and merge it now?", through: rig)
        await rig.push(OutcomeFrame(outcome: .idle))
        await rig.push(OutcomeFrame(outcome: .idle))

        await Self.speak("Do you want the tests run first?", through: rig)
        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 2)
    }

    /// A reply that was not a question is a reply the person is free to say nothing about.
    @Test("silence after a reply that asked nothing is left alone")
    func silenceAfterAStatementIsLeftAlone() async {
        let rig = await Self.rig()
        await Self.speak("The OutcomeCoordinator correlates Stop events to dispatched turns.", through: rig)

        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 0)
    }

    @Test("silence with nothing said before it is left alone")
    func silenceWithNoReplyAtAllIsLeftAlone() async {
        let rig = await Self.rig()

        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 0)
    }

    /// `ConfirmationGate` owns the empty transcript while a brief is pending — its header calls that case
    /// UNHEARD and consumes it deliberately, leaving the original timeout running.
    @Test("nothing is said while the confirmation gate is holding a question")
    func aPendingConfirmationOwnsTheSilence() async {
        let flag = PendingFlag(true)
        let rig = await Self.rig(pending: flag)
        await Self.speak("Shall I go ahead and merge it now?", through: rig)

        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 0, "the gate's own rule owns this silence")
    }

    @Test("once the gate has let go, the rule applies again")
    func theRuleReturnsWhenTheGateResolves() async {
        let flag = PendingFlag(true)
        let rig = await Self.rig(pending: flag)
        await Self.speak("Shall I go ahead and merge it now?", through: rig)
        await rig.push(OutcomeFrame(outcome: .idle))
        #expect(await Self.unheardCount(rig) == 0)

        await flag.set(false)
        await rig.push(OutcomeFrame(outcome: .idle))

        #expect(await Self.unheardCount(rig) == 1)
    }

    // MARK: - What it must not disturb

    @Test("the idle outcome still travels on, unconsumed")
    func theIdleOutcomeIsStillForwarded() async {
        let rig = await Self.rig()
        await Self.speak("Shall I go ahead and merge it now?", through: rig)

        await rig.push(OutcomeFrame(outcome: .idle))

        let types = await rig.types(at: 1)
        #expect(types.contains("OutcomeFrame"),
                "the turn's outcome is not this rule's to swallow")
    }

    @Test("an answered turn is committed to history exactly as before")
    func historyIsUnaffected() async {
        let store = ConversationHistoryStore()
        let rig = await ScriptedPipeline.replyHistory(store)

        await rig.push(LLMTextFrame(delta: "Shall I go ahead?"))
        await rig.push(SpokenTextFrame(text: "Shall I go ahead?"))
        await rig.push(TTSStoppedFrame())

        let messages = await store.messages
        #expect(messages.count == 1)
        #expect(messages.first?.text == "Shall I go ahead?")
    }
}
