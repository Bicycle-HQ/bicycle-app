import Foundation
import Base

extension Decide {

    /// The words the person knows for an option Bicycle asks about; Jev's `offer_choice` still reads the full labels.
    static func spokenName(_ option: JevAnswers.Option) -> String {
        switch option.key {
        case "draw": return "draw it on the whiteboard"
        case "island_answer": return "put it on an island"
        default: return option.label.prefix(1).lowercased() + option.label.dropFirst()
        }
    }
}
