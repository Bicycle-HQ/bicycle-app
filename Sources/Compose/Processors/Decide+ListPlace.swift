import Base
import Foundation
import KnowledgeBase
import VoiceTurn

extension Decide {
    /// A recited list never makes a new island.
    public enum ListPlace: Sendable, Equatable {
        /// A place on the board holds it: the view moves there.
        case show(Address)
        /// This turn's drawing or island carries it; the view already goes there.
        case inPlan
        /// Nothing holds it: the voice's spoken gist is all there is.
        case nowhere
    }

    /// The place whose label shares the most words with the items (at least `t.boardSubjectMatch`, and two unless the label has one); blocks beat islands on a tie.
    /// A word overlap, not a Jev answer: the list is found while the reply streams, after Jev was asked.
    public static func listPlace(items: [String], plan: TurnPlan, turn: Turn, board: BoardState,
                                 t: Thresholds) -> ListPlace {
        if plan.pieces.contains(where: { piece in
            switch piece.content {
            case .island, .whiteboard: true
            case .voice, .line, .steps, .decision: false
            }
        }) { return .inPlan }
        let words = ConversationTopic.contentWords((items + [turn.text]).joined(separator: " "))
            .subtracting(requestWords)
        guard !words.isEmpty else { return .nowhere }
        var best: (address: Address, score: Double, block: Bool)?
        for place in board.places where place.kind != .control {
            let label = ConversationTopic.contentWords(place.label).subtracting(requestWords)
            guard !label.isEmpty else { continue }
            let shared = label.intersection(words).count
            guard shared >= min(2, label.count) else { continue }
            let score = Double(shared) / Double(label.count)
            guard score >= t.boardSubjectMatch else { continue }
            let block = place.kind != .island
            if best == nil || score > best!.score || (score == best!.score && block && !best!.block) {
                best = (place.address, score, block)
            }
        }
        return best.map { .show($0.address) } ?? .nowhere
    }
}
