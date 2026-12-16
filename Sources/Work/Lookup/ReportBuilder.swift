import Base
import Runtime
import KnowledgeBase
import Foundation

extension LookupRunner {
    /// Every tool stays allowed; consent is filled only when the agent chose to stop and ask.
    static let reportRules = """
        Also return your report on the run. `notice` is one plain sentence \
        saying what happened, said aloud to the person when you finish: for \
        a question, the answer in one sentence; for a task, what you did. \
        `claims` lists what you learned, one entry per finding, each with \
        `text` and, when it came from one, `source` (the file path or URL). \
        `changes` lists each thing you changed, one entry each: `target` is \
        the file path, URL or board element id you changed, and `why` is one \
        line on why. Leave `changes` empty when you changed nothing. Fill \
        `consent` only when you stopped before an outside action (sending a \
        message, paying, deleting, publishing, or another action that leaves \
        this machine or cannot be undone) to ask the person instead of doing \
        it: `effect` is send, pay, delete, publish or other, `action` names \
        an other action in a few words, and `question` is the yes-or-no \
        question the person will hear. Otherwise leave `consent` out. Fill \
        `consent_condition` only when you were asked to check a condition \
        the person put on their yes: `met` is true only when you confirmed \
        it holds, and `evidence` is one line saying how you know. A \
        condition only the person can satisfy is not met.

        \(CustomerFirst.rule) This holds for `notice` and `detail`.
        """

    /// Absent, null or malformed fields read as empty; they never fail the answer.
    static func reportFields(from payload: [String: Any]) -> ReportFields {
        ReportFields(notice: trimmed(payload["notice"]) ?? "",
                     claims: reportClaims(from: payload["claims"]),
                     changes: reportChanges(from: payload["changes"]),
                     consent: consentRequest(from: payload["consent"]),
                     consentCondition: consentCondition(from: payload["consent_condition"]))
    }

    private static func consentCondition(from value: Any?) -> ConsentConditionResult? {
        guard let object = value as? [String: Any], let met = object["met"] as? Bool else { return nil }
        return ConsentConditionResult(met: met, evidence: trimmed(object["evidence"]) ?? "")
    }

    private static func trimmed(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.isEmpty ? nil : result
    }

    private static func reportClaims(from value: Any?) -> [Decide.Claim] {
        guard let items = value as? [Any] else { return [] }
        return items.compactMap { item in
            if let text = trimmed(item) { return Decide.Claim(text: text) }
            guard let object = item as? [String: Any], let text = trimmed(object["text"]) else { return nil }
            return Decide.Claim(text: text, source: trimmed(object["source"]))
        }
    }

    private static func reportChanges(from value: Any?) -> [ReportFields.Change] {
        guard let items = value as? [[String: Any]] else { return [] }
        return items.compactMap { object in
            guard let target = trimmed(object["target"]) else { return nil }
            return ReportFields.Change(target: target, why: trimmed(object["why"]) ?? "")
        }
    }

    private static func consentRequest(from value: Any?) -> Decide.ConsentRequest? {
        guard let object = value as? [String: Any], let question = trimmed(object["question"]) else { return nil }
        let raw = trimmed(object["effect"])?.lowercased() ?? "other"
        let effect: Effect
        switch raw {
        case "send": effect = .send
        case "pay": effect = .pay
        case "delete": effect = .delete
        case "publish": effect = .publish
        default: effect = .other(trimmed(object["action"]) ?? (raw == "other" ? question : raw))
        }
        return Decide.ConsentRequest(effect: effect, question: question)
    }
}

public enum ReportBuilder {

    /// An agent that ignored the format gets the first sentence of `spoken` as its notice, with no claims or changes.
    public static func report(task: UUID?, answer: LookupAnswer,
                              requestedBy: Patch.Actor = .localPerson,
                              resolve: (String) -> Address? = { _ in nil }) -> Decide.Report {
        let fields = answer.report
        var notice = fields.notice
        if notice.isEmpty { notice = firstSentence(answer.spoken) }
        if notice.isEmpty { notice = firstSentence(answer.detail) }
        let changes = fields.changes.compactMap { change -> Decide.Report.Change? in
            guard let address = address(for: change.target, resolve: resolve) else { return nil }
            return Decide.Report.Change(address: address, why: change.why)
        }
        return Decide.Report(task: task, notice: notice, requestedBy: requestedBy, claims: fields.claims,
                             changes: changes, outcome: .finished, consent: fields.consent,
                             consentCondition: fields.consentCondition)
    }

    public static func failed(task: UUID?, notice: String,
                              requestedBy: Patch.Actor = .localPerson) -> Decide.Report {
        Decide.Report(task: task, notice: notice, requestedBy: requestedBy, outcome: .failed)
    }

    /// Spoken, so it stays plain; the brief and reason go to the Activity row.
    public static func failureNotice(brief: String, reason: String) -> String {
        SpokenFailure.agentStopped
    }

    public static func authoringFailureNotice(title: String, reason: String) -> String {
        SpokenFailure.explanationStopped
    }

    public static func address(for target: String, resolve: (String) -> Address? = { _ in nil }) -> Address? {
        let text = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let known = resolve(text) { return known }
        let lower = text.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return .url(text) }
        if text.hasPrefix("/") || text.hasPrefix("~") || text.hasPrefix("./") || text.hasPrefix("../")
            || text.contains("/") || lower.hasPrefix("file://") {
            return .file(text)
        }
        if let dot = text.lastIndex(of: "."), !text.contains(" "), text.index(after: dot) < text.endIndex {
            return .file(text)
        }
        return Address(surface: text)
    }

    private static let abbreviations: Set<String> = [
        "e.g", "i.e", "eg", "ie", "vs", "mr", "mrs", "ms", "dr", "st", "fig", "approx", "cf", "etc",
    ]

    /// Skips abbreviations ("e.g.", "Dr.") and periods inside a word ("3.5", "A.swift").
    public static func firstSentence(_ text: String) -> String {
        let chars = Array(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var index = 0
        while index < chars.count {
            let char = chars[index]
            if char == "\n" { return String(chars[..<index]).trimmingCharacters(in: .whitespaces) }
            if char == "." || char == "!" || char == "?" {
                let atEnd = index + 1 >= chars.count
                if atEnd || chars[index + 1].isWhitespace {
                    if char != "." || !endsInAbbreviation(chars, before: index) {
                        return String(chars[...index])
                    }
                }
            }
            index += 1
        }
        return String(chars)
    }

    private static func endsInAbbreviation(_ chars: [Character], before period: Int) -> Bool {
        var start = period
        while start > 0, !chars[start - 1].isWhitespace { start -= 1 }
        let word = String(chars[start..<period]).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "(\"'\u{201C}"))
        guard !word.isEmpty else { return false }
        if abbreviations.contains(word) { return true }
        let pieces = word.split(separator: ".", omittingEmptySubsequences: false)
        return pieces.count > 1 && pieces.allSatisfy { $0.count <= 2 && $0.allSatisfy(\.isLetter) && !$0.isEmpty }
    }
}
