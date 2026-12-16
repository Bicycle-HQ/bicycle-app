import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// These replay the run's turns through the voice node (Decide and Reply) with Jev's readings from the log;
/// the voice model, Jev and the board are the only fakes.
@Suite("Work owns the hand-off: a held offer never answers a work turn")
struct WorkOwnsHandoffSystemTests {

    typealias Wiring = DecideWiringTests
    typealias Choice = JevAnswers.Choice

    /// The Learn island's closing question, held as a named way deeper.
    static let deeper = Decide.BoardState(pendingOffer: Decide.Offer(
        asked: "Want me to go deeper into how the sensors report their data?",
        kind: .waysDeeper(island: "learn", options: [JevAnswers.Option(key: "sensors", label: "How the sensors report")],
                          pr: nil)))

    static func sent(_ frames: [any Frame]) -> [ToolCallFrame] {
        Wiring.calls(frames).filter { $0.name == VoiceTool.sendToSession.name }
    }

    @Test("an answer to the voice's question that asks for no work sends no agent")
    func answerToDeeperOfferSendsNoAgent() async throws {
        let answers = JevAnswers(
            requestIntelligible: 0.86, turnKind: Choice(.answerToOffer, confidence: 0.85),
            taskSpecified: 0.68, needsWork: 0.2, acceptsPendingOffer: 0.8,
            contextCoverage: Choice(.partial, confidence: 0.52), answerInContext: 0.18,
            answerSource: Choice(.model, confidence: 0.44))
        let rig = await Wiring.rig(sender: Wiring.sender("You read the car's own sensors over its OBD port."),
                                   router: Wiring.JevRouter([answers]), board: Self.deeper)
        let frames = await Wiring.turn("We just plan to read the data from the car sensor and do some memory", rig)
        #expect(Self.sent(frames).isEmpty)
    }

    @Test("a voice reply that says it hands off adds no dispatch the plan did not make")
    func voiceReplyAddsNoDispatch() async throws {
        let answers = JevAnswers(
            requestIntelligible: 0.93, turnKind: Choice(.respond, confidence: 1.0),
            taskSpecified: 0.73, needsWork: 0.19, contextCoverage: Choice(.complete, confidence: 0.9),
            answerSource: Choice(.model, confidence: 0.9))
        let rig = await Wiring.rig(
            sender: Wiring.sender("A phone app pairs with the adapter. I'll send a background agent to look into it."),
            router: Wiring.JevRouter([answers]))
        let frames = await Wiring.turn("Ideally, it should lean to a phone app.", rig)
        #expect(Self.sent(frames).isEmpty)
        #expect(!Wiring.plans(frames).contains { plan in
            plan.actions.contains { if case .dispatch = $0 { true } else { false } }
        })
    }
}
