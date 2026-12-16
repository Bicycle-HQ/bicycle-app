import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// A final plan that lands after the voice started.
@Suite("Late final plan: append on the default plan, ignore after a Jev plan")
struct LateFinalPlanTests {

    // MARK: - Case B

    @Test("case B: the voice started on the pause plan; a different late final plan changes nothing")
    func pausePlanIgnoresLateFinalPlan() async throws {
        let router = Wave4ReviewFixTests.PauseFinalRouter(pause: Wave4ReviewFixTests.answers(),
                                                          final: Wave4ReviewFixTests.answers(place: .island))
        let trace = TraceLog()
        let llm = VoiceTurnNode(sender: Wave4ReviewFixTests.sender("I did not draw one because it was short."),
                                credential: LLMProcessorTests.credential(),
                                context: { BoardEvidenceTests.base() }, router: router, speculativeJev: true,
                                trace: { trace.accept($0) })
        let rig = await TurnPathRound2Tests.rig(llm)
        await rig.pipeline.push(TurnPathRound2Tests.speech())
        await rig.pipeline.push(InterimTranscriptionFrame(text: "why did you not draw an island"))
        for _ in 0..<3 { await rig.pipeline.push(TurnPathRound2Tests.silence()) }
        await rig.settle()
        _ = await waitUntil { await router.pauseCalls == 1 }
        await llm.speculativeJev?.settled()
        let words = "why did you not draw an island for it?"
        await rig.pipeline.push(LLMRequestFrame(messages: [ConversationMessage(role: .user, text: words)],
                                                userUtterance: words))
        _ = await waitUntil(6) { await TurnPathRound2Tests.ends(rig) >= 1 }
        try await Task.sleep(for: .milliseconds(400))
        await rig.settle()
        let frames = await rig.frames(at: 1)

        let plans = frames.compactMap { ($0 as? TurnPlanFrame)?.plan }
        #expect(plans.first?.source == .pause)
        #expect(plans.map(\.version) == [1], "no revision: \(plans.map(\.traceLine))")
        #expect(TurnProgramWiringTests.presentations(frames).isEmpty)
        let spoken = frames.compactMap { $0 as? LLMTextFrame }.map(\.delta).joined()
        #expect(!spoken.contains(ReplyProcessor.lateIslandLine))
        #expect(!trace.lines.contains { $0.hasPrefix("placement: the final plan replaces") })
    }
}
