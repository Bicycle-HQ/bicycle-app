import Foundation
import Base

extension Decide {
    /// Words that say how to answer, not what about; never count toward a board match. Fallback only, when Jev did not answer.
    public static let requestWords: Set<String> = [
        "explain", "describe", "show", "draw", "walk", "through", "work", "mean", "tell", "talk",
        "whiteboard", "island", "board", "diagram", "drawing", "sketch", "part", "section", "new",
    ]
}
