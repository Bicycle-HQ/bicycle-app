import Foundation
import Base

extension Decide {

    /// When the pause plan was held (`mayActEarly` false) nothing of it ran, so the revision is the whole final plan.
    public struct Revision: Sendable, Equatable {
        /// The final plan's pieces and actions under the pause plan's voice once that voice has started.
        public var plan: TurnPlan
        public var added: [Piece]
        /// Only pieces not yet shown.
        public var dropped: [String]
        /// Less those the pause plan already ran.
        public var actions: [Action]
        public var withdrawn: [Action]
        public var followUp: FollowUp?
        public var walkAdded: Walk? = nil
        public var walkWithdrawn: Walk? = nil
        /// The final plan targets a different place (or none), so it is in force even when nothing else changes.
        public var targetChanged: Bool = false

        public var isNone: Bool {
            added.isEmpty && dropped.isEmpty && actions.isEmpty && withdrawn.isEmpty && followUp == nil
                && walkAdded == nil && walkWithdrawn == nil && !targetChanged
        }
    }

    public struct FollowUp: Sendable, Equatable {
        /// `nil` lets the voice model say one short line.
        public var line: String?
        /// Held once it is heard.
        public var offer: Offer?

        public init(line: String? = nil, offer: Offer? = nil) {
            self.line = line
            self.offer = offer
        }
    }

    /// The voice never changes once started; a dropped piece goes only if not yet shown. Pass
    /// `pauseRan: true` when the caller already ran the pause plan, so its actions never run twice.
    public static func revise(pause: TurnPlan, final: TurnPlan, shown: Set<String> = [],
                              pauseRan: Bool? = nil) -> Revision {
        let finalOther = final.pieces.filter { !$0.isSpoken }
        guard pauseRan ?? mayActEarly(pause) else {
            return Revision(plan: final, added: finalOther, dropped: [], actions: final.actions, withdrawn: [],
                            followUp: nil, walkAdded: final.walk)
        }
        let pauseOther = pause.pieces.filter { !$0.isSpoken }
        func same(_ a: Piece, _ b: Piece) -> Bool { a.id == b.id && a.target == b.target && a.reserved == b.reserved }
        let added = finalOther.filter { piece in !pauseOther.contains { same($0, piece) } }
        let gone = pauseOther.filter { piece in !finalOther.contains { same($0, piece) } }
        let dropped = gone.filter { !shown.contains($0.id) }
        let kept = gone.filter { shown.contains($0.id) }
        let actions = final.actions.filter { !pause.actions.contains($0) }
        let withdrawn = pause.actions.filter { action in
            guard !final.actions.contains(action) else { return false }
            return dropped.contains { piece in
                switch action {
                case let .amend(address): piece.target == address
                case let .openIsland(address), let .draw(address): piece.reserved == address
                default: false
                }
            }
        }

        var followUp: FollowUp?
        let pauseLines = pause.pieces.compactMap { if case let .line(text) = $0.content { text } else { nil } }
        let newLine = final.pieces.lazy.compactMap { if case let .line(text) = $0.content { text } else { nil } }
            .first { !pauseLines.contains($0) }
        if case .control = final.intent {
            followUp = nil
        } else if let newLine {
            followUp = FollowUp(line: newLine, offer: final.offer)
        } else if !added.isEmpty || final.isTaskLike && !pause.isTaskLike {
            followUp = FollowUp()
        }

        var plan = final
        plan.pieces = pause.pieces.filter(\.isSpoken) + finalOther + kept
        plan.voiceBudget = pause.voiceBudget
        // An offer is held only once it was heard.
        plan.offer = followUp?.offer ?? pause.offer
        let walkChanged = pause.walk != final.walk
        return Revision(plan: plan, added: added, dropped: dropped.map(\.id), actions: actions,
                        withdrawn: withdrawn, followUp: followUp,
                        walkAdded: walkChanged ? final.walk : nil,
                        walkWithdrawn: walkChanged ? pause.walk : nil,
                        targetChanged: pause.shownTarget != final.shownTarget)
    }

    /// The final placement wins unless the pause one was named or selected and the final one is a guess.
    public static func settlePlacement(pause: TurnPlan, final: TurnPlan) -> TurnPlan {
        guard let kept = pause.answerPlace, let heard = final.answerPlace, kept != heard,
              pause.placementPick?.strength == .strong, final.placementPick?.strength != .strong else { return final }
        return pause
    }

    /// Only an answer or a look may start early, so nothing is sent, stopped or accepted on words that may change.
    public static func mayActEarly(_ plan: TurnPlan) -> Bool {
        switch plan.intent {
        case .answer, .show:
            // An answer that sends a lookup (the coverage gate) waits too.
            return plan.offer == nil && !plan.pieces.contains { if case .line = $0.content { true } else { false } }
                && !plan.actions.contains { if case .dispatch = $0 { true } else { false } }
        default:
            return false
        }
    }

    /// Skipped only for a spoken-only answer whose final transcript equals the partial.
    public static func needsFinalCheck(partial: String, final: String, plan: TurnPlan) -> Bool {
        // Content words alone would drop "how" and "could": "how would you fix it" is not "could you fix it".
        !(normalised(partial) == normalised(final) && plan.isSpokenOnlyAnswer)
    }

    public static func normalised(_ text: String) -> String {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.joined(separator: " ")
    }
}

extension Decide.Piece {
    public var isSpoken: Bool {
        switch content {
        case .voice, .line: true
        // A decision is shown, not said; its question is a line of its own.
        case .island, .whiteboard, .steps, .decision: false
        }
    }
}

extension Decide.TurnPlan {
    public enum AnswerPlace: Equatable {
        case newIsland
        case existing(SurfaceID)
        case spokenOnly
    }

    /// `nil` for work, controls, a drawing or a fixed line.
    public var answerPlace: AnswerPlace? {
        switch intent {
        case .answer, .show: break
        default: return nil
        }
        if pieces.contains(where: { if case .whiteboard = $0.content { true } else { false } }) { return nil }
        switch placement {
        case .newIsland: return .newIsland
        case let .amend(address): return .existing(address.surface)
        case .none: break
        }
        if let surface = placeSurface { return .existing(surface) }
        return pieces.allSatisfy(\.isSpoken) ? .spokenOnly : nil
    }

    public var placeSurface: SurfaceID? {
        if case let .amend(address) = placement { return address.surface }
        if case let .show(address) = intent { return address.surface }
        for case let .show(address) in actions { return address.surface }
        return nil
    }

    public var shownTarget: Address? {
        if case let .show(address) = intent { return address }
        return nil
    }

    public var isSpokenOnlyAnswer: Bool {
        intent == .answer && offer == nil && actions.isEmpty && walk == nil
            && pieces.allSatisfy { $0.content == .voice }
    }
}

extension Decide.TurnPlan {
    public var isTaskLike: Bool {
        if case .work = intent { return true }
        if case .sendAgent = offer?.kind { return true }
        return false
    }
}
