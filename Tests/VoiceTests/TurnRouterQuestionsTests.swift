import Foundation
import Testing
@testable import Base
@testable import Decide

/// The dev page lists every question the turn router is asked, read from the same definitions the requests
/// are built from.
@Suite("Turn router question list")
struct TurnRouterQuestionsTests {

    @Test("the listed questions contain every key the turn request sends")
    func listCoversTurnRequest() {
        let input = VoiceTurnRoutingInput(
            utterance: "yes, send it", messages: [], availableContext: "",
            pendingOffer: VoicePendingOffer(offer: "Shall I send an agent?", brief: "look at the code"),
            afterRecall: true)
        let sent = Set(VoiceTurnAnswers.questions(.final, for: input).keys)
        let listed = Set(TurnRouterQuestions.catalog.map(\.key))
        #expect(sent.count >= 10)
        #expect(sent.isSubset(of: listed), "not listed: \(sent.subtracting(listed).sorted())")
        // Each listed entry carries the request's own instruction text.
        for (key, question) in VoiceTurnAnswers.questions(.final, for: input) {
            let instructions = (question as? [String: Any])?["instructions"] as? String
            #expect(TurnRouterQuestions.catalog.contains { $0.key == key && $0.instructions == instructions },
                    "\(key) listed with other wording")
        }
    }
}
