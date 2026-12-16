import Foundation

// A committed `Reveal` guess. Recorded as a journal row only, never a turn.
public struct IslandGuess: Equatable, Sendable {
    /// The `Reveal`'s openui-lang id; the question itself is found in the document.
    public let statementID: String
    public let choice: String
    /// Decided by the page, which holds the answer; the host does not re-judge.
    public let correct: Bool

    public init(statementID: String, choice: String, correct: Bool) {
        self.statementID = statementID
        self.choice = choice
        self.correct = correct
    }

    /// `nil` unless all three fields are present and non-blank: half a guess is worse than no prior.
    public init?(paramsJSON: String) {
        guard let data = paramsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = Self.text(object["statementId"]),
              let choice = Self.text(object["choice"]),
              let correct = object["correct"] as? Bool
        else { return nil }
        self.init(statementID: id, choice: choice, correct: correct)
    }

    private static func text(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Read when the guess is recorded. `nil` when the statement is missing or not a `Reveal`.
    public static func question(of statementID: String, in document: String) -> String? {
        for raw in document.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            guard OpenUILang.statementID(of: line) == statementID,
                  let equals = line.firstIndex(of: "=") else { continue }
            let right = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            guard right.hasPrefix("Reveal(") else { return nil }
            return firstStringLiteral(in: right)
        }
        return nil
    }

    /// With CONTRACT.md section 3's escapes decoded.
    private static func firstStringLiteral(in text: String) -> String? {
        var inside = false
        var escaped = false
        var out = ""
        for character in text {
            if escaped {
                switch character {
                case "n": out.append("\n")
                default: out.append(character)
                }
                escaped = false
            } else if character == "\\" {
                if inside { escaped = true }
            } else if character == "\"" {
                if inside { return out }
                inside = true
            } else if inside {
                out.append(character)
            }
        }
        return nil
    }
}

public extension IslandAction {
    /// Handled in `AppModel.islandAction` before `FollowUpDriver`, so a guess never becomes a turn.
    static let guessType = "guess"
}
