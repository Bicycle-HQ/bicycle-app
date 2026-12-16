import Foundation
import Base

extension Decide {
    /// Reads only the value; Jev already decided the turn is a `goto`.
    public static func spokenNumber(in text: String) -> Int? {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        for word in words {
            if let number = Int(word), number > 0 { return number }
            let digits = word.prefix { $0.isNumber }
            if !digits.isEmpty, let number = Int(digits), number > 0 { return number }   // "3rd"
            if let number = numberWords[word] { return number }
        }
        return nil
    }

    private static let numberWords: [String: Int] = {
        let cardinals = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                         "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
                         "eighteen", "nineteen", "twenty"]
        let ordinals = ["first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
                        "tenth", "eleventh", "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth",
                        "seventeenth", "eighteenth", "nineteenth", "twentieth"]
        var map: [String: Int] = [:]
        for (index, word) in cardinals.enumerated() { map[word] = index + 1 }
        for (index, word) in ordinals.enumerated() { map[word] = index + 1 }
        return map
    }()

    /// "check" matches Retry, whose label reads "Check again" on an island waiting for Node.js.
    public static func buttonWords(_ control: ServeControl) -> [String] {
        let first = control.buttonTitle?.split(separator: " ").first.map { $0.lowercased() }
        let extra = control == .retry ? ["check"] : []
        return (first.map { [$0] } ?? []) + extra
    }
}

extension Decide.Line {
    public static func whichButton(_ titles: [String]) -> String {
        titles.isEmpty ? "Which button?" : "Which one: " + titles.joined(separator: " or ") + "?"
    }
}
