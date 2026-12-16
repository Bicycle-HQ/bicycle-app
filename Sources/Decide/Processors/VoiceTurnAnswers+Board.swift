import Foundation
import Base
import KnowledgeBase

extension VoiceTurnAnswers {
    /// Keeps the assembled voice prompt too: on the board record alone the final call misread work requests as plain answers.
    public static func turnState(_ input: VoiceTurnRoutingInput, board record: BoardContext) -> [String: Any] {
        addingBoard(turnState(input), input, board: record)
    }

    /// Every call in a turn gets the full assembled context and the board record.
    public static func addingBoard(_ state: [String: Any], _ input: VoiceTurnRoutingInput,
                                   board record: BoardContext) -> [String: Any] {
        var state = state
        var record = record
        record.conversation.turns = input.messages
        if let offer = input.pendingOffer { record.conversation.heldOffer = offer.offer }
        state["board"] = BoardContextViews.jevState(record)
        return state
    }
}
