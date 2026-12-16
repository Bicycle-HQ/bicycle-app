import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// Decide uses that call when the request arrives instead of making its own; with no call in flight for those
/// words (a typed turn, or words the request changed) it makes its own as before.
@Suite("Early final call: started on the final words, used by Decide")
struct EarlyFinalCallTests {

    static func llm(_ router: DecideWiringTests.JevRouter, sender: any VoiceStreaming,
                    trace: TraceLog) -> VoiceTurnNode {
        VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                      context: { BoardEvidenceTests.base() }, router: router, speculativeJev: true,
                      trace: { trace.accept($0) })
    }

    static func request(_ words: String) -> LLMRequestFrame {
        LLMRequestFrame(messages: [ConversationMessage(role: .user, text: words)], userUtterance: words)
    }

    @Test("the final call starts on the final words before the request, and Decide uses it")
    func finalCallStartsAheadAndIsUsed() async throws {
        let router = DecideWiringTests.JevRouter([DecideWiringTests.answers(.respond, size: 0)])
        let trace = TraceLog()
        let llm = Self.llm(router, sender: DecideWiringTests.sender("Paste reads the clipboard."), trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await llm.finalWordsKnown("How does paste work?", operationID: UUID())
        #expect(await waitUntil(2) { await router.finalInputs.count == 1 }, "started before the request")
        let early = try #require(await router.finalInputs.first)
        #expect(early.utterance == "How does paste work?")

        await rig.pipeline.push(Self.request("How does paste work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        #expect(await router.finalInputs.count == 1, "Decide made no call of its own")
        let plans = (await rig.frames(at: 1)).compactMap { ($0 as? TurnPlanFrame)?.plan }
        #expect(plans.first?.source == .final, "the voice started on the early call's answers")
        #expect(trace.lines.contains { $0.hasPrefix("jev final call reused") })
    }

    @Test("words the request changed: Decide makes its own final call on the request's words")
    func changedWordsFallBackToOwnCall() async throws {
        let router = DecideWiringTests.JevRouter([DecideWiringTests.answers(.respond, size: 0),
                                                  DecideWiringTests.answers(.respond, size: 0)])
        let trace = TraceLog()
        let llm = Self.llm(router, sender: DecideWiringTests.sender("Copy writes the clipboard."), trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await llm.finalWordsKnown("How does paste work?", operationID: UUID())
        _ = await waitUntil(2) { await router.finalInputs.count == 1 }
        await rig.pipeline.push(Self.request("And how does copy work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        let inputs = await router.finalInputs
        #expect(inputs.count == 2)
        #expect(inputs.last?.utterance == "And how does copy work?")
    }

    @Test("with no early call (a typed turn), Decide makes the final call itself")
    func noEarlyCallMakesItsOwn() async throws {
        let router = DecideWiringTests.JevRouter([DecideWiringTests.answers(.respond, size: 0)])
        let trace = TraceLog()
        let llm = Self.llm(router, sender: DecideWiringTests.sender("Paste reads the clipboard."), trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await rig.pipeline.push(Self.request("How does paste work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        #expect(await router.finalInputs.count == 1)
        #expect(!trace.lines.contains { $0.hasPrefix("jev final call reused") })
    }

    // MARK: - always on, Jev alone until used

    /// Its early call fails; the final call and the fallback after a used early call that failed are counted.
    actor FailingEarlyRouter: VoiceTurnRouting {
        private(set) var earlyCalls = 0
        private(set) var finalCalls = 0
        private(set) var afterFailed = 0
        struct Down: Error {}

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            guard moment == .final else { return nil }
            finalCalls += 1
            return DecideWiringTests.answers(.respond, size: 0)
        }

        func jevFinalEarly(_ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            earlyCalls += 1
            throw Down()
        }

        func finalAfterEarlyFailed(_ input: VoiceTurnRoutingInput, error: any Error) async throws -> JevAnswers? {
            afterFailed += 1
            return DecideWiringTests.answers(.respond, size: 0)
        }
    }

    static func node(_ router: any VoiceTurnRouting, speculativeJev: Bool, trace: TraceLog) -> VoiceTurnNode {
        VoiceTurnNode(sender: DecideWiringTests.sender("Paste reads the clipboard."),
                      credential: LLMProcessorTests.credential(), context: { BoardEvidenceTests.base() },
                      router: router, speculativeJev: speculativeJev, trace: { trace.accept($0) })
    }

    @Test("with speculative Jev off, the final call still starts on the final words and is used")
    func startsWithSpeculativeJevOff() async throws {
        let router = DecideWiringTests.JevRouter([DecideWiringTests.answers(.respond, size: 0)])
        let trace = TraceLog()
        let llm = Self.node(router, speculativeJev: false, trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await llm.finalWordsKnown("How does paste work?", operationID: UUID())
        #expect(await waitUntil(2) { await router.finalInputs.count == 1 }, "started before the request")
        await rig.pipeline.push(Self.request("How does paste work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        #expect(await router.finalInputs.count == 1)
        #expect(trace.lines.contains { $0.hasPrefix("jev final call reused") })
    }

    @Test("an early call that failed and was not used never takes the final call's failure path")
    func unusedFailedEarlyCallDoesNotMarkJevDown() async throws {
        let router = FailingEarlyRouter()
        let trace = TraceLog()
        let llm = Self.node(router, speculativeJev: false, trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await llm.finalWordsKnown("How does paste work?", operationID: UUID())
        #expect(await waitUntil(2) { await router.earlyCalls == 1 })
        await rig.pipeline.push(Self.request("And how does copy work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        #expect(await router.afterFailed == 0, "no mark-down and no fallback for an unused early call")
        #expect(await router.finalCalls == 1, "Decide made its own final call")
    }

    @Test("an early call that failed and was used takes the final call's failure path once")
    func usedFailedEarlyCallFallsBack() async throws {
        let router = FailingEarlyRouter()
        let trace = TraceLog()
        let llm = Self.node(router, speculativeJev: false, trace: trace)
        let rig = await TurnPathRound2Tests.rig(llm)

        await llm.finalWordsKnown("How does paste work?", operationID: UUID())
        #expect(await waitUntil(2) { await router.earlyCalls == 1 })
        await rig.pipeline.push(Self.request("How does paste work?"))
        _ = await waitUntil(4) { await TurnPathRound2Tests.ends(rig) >= 1 }
        await rig.settle()

        #expect(await router.afterFailed == 1)
        #expect(await router.finalCalls == 0)
    }
}

