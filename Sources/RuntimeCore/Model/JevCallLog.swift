import Foundation

/// One trace line per turn-router call, only while dev mode logs them; the utterance is quoted, other fields given by size.
public enum JevCallLog {
    static let quotedFields: Set<String> = ["user_utterance", "query"]

    public static func line(kind: String, operationID: String?, state: [String: Any],
                            questions: [String: Any], answers: [String: Any]?,
                            failure: String? = nil) -> String {
        var parts = ["jev call kind=\(kind)"]
        if let operationID { parts.append("op=\(operationID)") }
        parts.append("questions=\(questions.keys.sorted().joined(separator: ","))")
        if let answers {
            let read = questions.keys.sorted().map { "\($0):\(answer(answers[$0]))" }
            parts.append("answers=" + read.joined(separator: " "))
        } else {
            parts.append("answers=none failed=\(quoted(failure ?? "unknown"))")
        }
        parts.append("state=" + summary(state))
        return parts.joined(separator: " ")
    }

    public static func answer(_ value: Any?) -> String {
        guard let answer = value as? [String: Any] else { return "unanswered" }
        if let noul = number(answer["noul"]) { return "noul=" + String(format: "%.2f", noul) }
        if let score = number(answer["score"]) {
            let confidence = number(answer["confidence"]).map { String(format: "@%.2f", $0) } ?? ""
            return "score=" + String(format: "%.2f", score) + confidence
        }
        if let choice = answer["choice"] as? String {
            let confidence = number(answer["confidence"]).map { String(format: "@%.2f", $0) } ?? ""
            return "choice=\(choice)\(confidence)"
        }
        return "unreadable"
    }

    static func summary(_ state: [String: Any]) -> String {
        state.keys.sorted().map { key in
            let value = state[key]!
            if quotedFields.contains(key), let text = value as? String { return "\(key)=\(quoted(text))" }
            return "\(key)=\(characters(value))c"
        }.joined(separator: " ")
    }

    static func characters(_ value: Any) -> Int {
        if let text = value as? String { return text.count }
        guard JSONSerialization.isValidJSONObject([value]),
              let data = try? JSONSerialization.data(withJSONObject: [value], options: [.sortedKeys])
        else { return String(describing: value).count }
        return max(0, String(decoding: data, as: UTF8.self).count - 2)
    }

    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n") + "\""
    }

    private static func number(_ value: Any?) -> Double? {
        (value as? Double) ?? (value as? NSNumber)?.doubleValue
    }
}
