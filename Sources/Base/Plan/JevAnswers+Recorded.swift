import Foundation

extension JevAnswers {
    /// Answers from a replay case's `jev` (a number is P(true); probabilities become a choice).
    public init(recorded jev: [String: Any]) {
        self.init(answers: Self.systemOneAnswers(jev))
    }

    /// A choice's `choice` is the most likely option (ties to the first sorted key); an object with `choice` passes as is.
    static func systemOneAnswers(_ jev: [String: Any]) -> [String: Any] {
        var answers: [String: Any] = [:]
        for (key, value) in jev {
            if let number = value as? NSNumber {
                answers[key] = ["noul": number.doubleValue]
            } else if let object = value as? [String: Any] {
                if object["choice"] != nil || object["noul"] != nil || object["score"] != nil {
                    answers[key] = object
                    continue
                }
                let probabilities = object.compactMapValues { ($0 as? NSNumber)?.doubleValue }
                let top = probabilities.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.first
                answers[key] = ["choice": top?.key ?? "none", "confidence": top?.value ?? 0,
                                "probabilities": probabilities]
            }
        }
        return answers
    }
}
