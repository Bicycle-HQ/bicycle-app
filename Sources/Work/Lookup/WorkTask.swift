import Base
import Runtime
import KnowledgeBase
import Foundation
import VoiceTurn

extension TaskEvent {
    public var messageToAgent: String? {
        switch self {
        case .confirm:
            return "The person confirmed: go ahead with what you are doing."
        case let .refine(text, by):
            return by == WorkTask.canvas ? text
                : "The person added this to the request; take it into account: \(text)"
        case let .askAgent(text, by):
            let asker: String
            switch by {
            case .person: asker = "The person"
            case let .agent(name): asker = "The \(name)"
            }
            return "\(asker) asks: \(text)\nInclude the answer in your final answer."
        case let .consentAnswer(granted, effect, _):
            return granted
                ? "The person said yes to \(effect.spoken): go ahead."
                : "The person said no to \(effect.spoken): skip that action and continue with the rest of the task."
        case let .consentCondition(words, effect, _):
            return ConsentCoordinator.conditionMessage(words, effect: effect)
        case .cancel, .needsConsent:
            return nil
        }
    }
}

public extension TaskEvent {

    /// An explicit `.open` is new work whatever its words. No word lists: Jev decides.
    static func resolve(proposal: TaskProposal?, utterance: String?, brief: String,
                        openTask: WorkTask?, by actor: WorkTask.Actor = WorkTask.person,
                        namesRoute: Bool = false) -> TaskEvent? {
        guard openTask != nil else { return nil }
        // Strip the subject DispatchSink kept; the comparisons are about the person's words.
        let brief = strippingSubject(brief)
        let words = utterance?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            ? utterance! : brief
        switch proposal {
        case .confirm:
            return .confirm(by: actor)
        case .refine:
            return .refine(words, by: actor)
        case .openFromOffer:
            return nil
        case .open:
            // "Make it shorter" during a running task: short, points back, names nothing new.
            guard !namesRoute, sameRequest(brief, words), isShortReferBack(words),
                  !namesSomething(words), !isVideoRequest(words) else { return nil }
            return .refine(words, by: actor)
        case nil:
            return nil
        }
    }

    /// A bare spoken confirmation answers the waiting dispatch sheet, unless it is a yes to a held offer.
    static func answersPendingSheet(utterance: String?, brief: String, proposal: TaskProposal?,
                                    sheetWaiting: Bool) -> Bool {
        guard sheetWaiting, proposal != .openFromOffer else { return false }
        let words = utterance?.isEmpty == false ? utterance! : brief
        return isPlainYesToDispatchSheet(words)
    }
}
