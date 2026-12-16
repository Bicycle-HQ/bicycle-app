import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

public extension TaskEvent {

    /// The one place Canvas builds the `send_to_session` input for its own dispatches. `routeFields` merge last, so a route named this turn wins over a held one.
    static func dispatchInput(brief: String, understood: String, utterance: String,
                              heldRequest: String? = nil, proposal: TaskProposal = .open,
                              heldRouteFields: [String: String] = [:],
                              routeFields: [String: String] = [:]) -> [String: String] {
        var input = [
            "brief": brief,
            "understood": understood,
            VoiceTool.intentKey: DispatchIntent.change.rawValue,
            VoiceTool.dispatchUtteranceKey: utterance,
        ]
        if let heldRequest { input[VoiceTool.heldRequestKey] = heldRequest }
        // Always written, `open` included, so a yes to a held offer is never read as a yes to the running task.
        input[proposalKey] = proposal.rawValue
        input.merge(heldRouteFields) { _, held in held }
        input.merge(routeFields) { _, requested in requested }
        return input
    }

    static let passedOnNotice = "I'll pass that on when the agent finishes this step."

    /// `nil` when nothing is said.
    static func spokenLine(for outcome: TaskEventOutcome, proposal: TaskProposal?, words: String) -> String? {
        switch outcome {
        case .queued:
            return passedOnNotice
        case .delivered, .resumed:
            // On a refinement the voice model said nothing, so this is the one line heard.
            guard proposal == .confirm || proposal == .refine else { return nil }
            return ReplyProcessor.taskConfirmedNotice
        case .recorded, .cancelled, .noOpenTask:
            return nil
        }
    }
}
