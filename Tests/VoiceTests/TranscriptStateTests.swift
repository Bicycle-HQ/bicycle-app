import Foundation
import Testing
@testable import Base
@testable import Decide

/// A call on partial words also carries the note that the person may not have finished.
@Suite("Jev state: partial or final words")
struct TranscriptStateTests {

    static let input = VoiceTurnRoutingInput(utterance: "why did you not draw an island", messages: [],
                                             availableContext: "context")

    @Test("the pause and early calls are partial and carry the note")
    func partialCallsCarryTheNote() {
        for moment in [JevCallMoment.pause, .early] {
            let state = VoiceTurnAnswers.stamped(VoiceTurnAnswers.turnState(Self.input), moment: moment)
            #expect(state["user_utterance"] as? String == "why did you not draw an island")
            #expect(state["transcript"] as? String == "partial", "\(moment)")
            #expect(state["transcript_note"] as? String == VoiceTurnAnswers.partialTranscriptNote, "\(moment)")
        }
        #expect(VoiceTurnAnswers.partialTranscriptNote
            == "The person may not have finished. Answer from these words only, and say if the rest can change the answer.")
    }

    @Test("the final and post-answer calls are final, with no note")
    func finalCallsAreFinal() {
        for moment in [JevCallMoment.final, .post] {
            let state = VoiceTurnAnswers.stamped(VoiceTurnAnswers.turnState(Self.input), moment: moment)
            #expect(state["transcript"] as? String == "final", "\(moment)")
            #expect(state["transcript_note"] == nil, "\(moment)")
        }
    }
}
