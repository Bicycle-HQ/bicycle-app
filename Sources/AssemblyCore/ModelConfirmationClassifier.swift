import Foundation
import Base
import Decide

/// Prompt and reply reading copied from the Mac's `LiveConfirmationClassifier`, which this target cannot import.
struct ModelConfirmationClassifier: ConfirmationClassifying {
    struct Malformed: Error, LocalizedError {
        let detail: String
        var errorDescription: String? { "Malformed classifier response: \(detail)" }
    }

    let classify: CoreTurnRouter.Classify

    func classify(brief: String, reply: String) async throws -> ConfirmationDecision {
        let text = try await classify(Self.instructions, "Proposed brief: \(brief)\n\nReply: \(reply)")
        return try Self.decision(from: text)
    }

    static let instructions = """
        You are classifying a reply to a pending confirmation in a hands-free \
        voice assistant. The assistant proposed a BRIEF describing work it \
        wants to do; the person replied. Decide what their reply means for \
        that brief.

        Do not pattern-match on individual words. A reply that opens with an \
        affirmation but goes on to narrow, qualify, or change the brief is an \
        AMEND, not a CONFIRM — someone being asked to confirm is exactly the \
        person who has just thought of a refinement, so amend is the likely \
        case, not the exception. Example: "yes — but only the empty-file \
        case, not the whole suite" is an amend whose revised brief keeps only \
        the empty-file case.

        AMEND is only for the SAME work. It changes HOW or WHAT of the brief \
        on the table: its scope, its target, or a constraint on it. A reply \
        that adds a DIFFERENT task is never an amend, however naturally it \
        follows — typically it starts "also", "and also", "one more thing", \
        or simply names another subject. Two cases, both unrelated: the \
        brief is "push this branch to the remote" and they say "also check \
        Reliance" — checking a stock is not a way of pushing a branch; the \
        brief is "book the 9am dentist appointment" and they say "one more \
        thing, what's the weather tomorrow" — the weather is not a property \
        of the appointment. Folding either into the brief dispatches work \
        nobody asked for under an answer nobody gave. And an amend is not a \
        yes: choose amend only when the reply also clearly agrees to go; \
        otherwise the amend is still waiting on an answer.

        Two replies are not answers at all.

        UNRELATED — they are talking about something else: a new request, or \
        a question about another subject. "Also send a codex agent at the \
        flaky upload test" and "what time does the pharmacy shut" are both \
        unrelated — one is about this machine and one is about an errand, and \
        neither says anything about the brief on the table. The question has \
        not been answered, so choose unrelated rather than bending the \
        sentence into an amend.

        UNCLEAR — the words came through broken and mean nothing either way: \
        "nose top", "ahead life", half a word, a fragment with no verb. Not a \
        decision, not a request. A bare fragment of a yes is unclear too, \
        never a confirm: "ahead", "a head", "goal doubt" are pieces of "go \
        ahead" with words dropped out of them, and a confirm given on one of \
        those starts work that cannot be taken back. Re-ask instead.

        A terse, sloppy or impatient answer is still an answer, NEVER \
        unrelated and never unclear: "go", "go ahead", "yes", "yeah", "do \
        it", "yeah fine whatever go on", "haan", "nope", "mm do it", "uh go \
        ahead" are confirms or cancels — a recognisable affirmative or \
        refusal stands however much filler surrounds it. Choose unrelated \
        only when the person is clearly on another subject, and unclear only \
        when you cannot make words out of it or all you have is a fragment \
        of a yes.

        Respond with ONLY one JSON object, no other text, in exactly one of \
        these shapes:
        {"decision": "confirm"}
        {"decision": "amend", "revised_brief": "<the brief, rewritten to match what they actually want>"}
        {"decision": "cancel"}
        {"decision": "unrelated"}
        {"decision": "unclear"}
        """

    static func decision(from text: String) throws -> ConfirmationDecision {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end else {
            throw Malformed(detail: "no JSON object in response: \(text)")
        }
        let slice = text[start...end]
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decision = object["decision"] as? String else {
            throw Malformed(detail: "unparseable JSON: \(slice)")
        }
        switch decision {
        case "confirm": return .confirm
        case "amend":
            guard let revised = (object["revised_brief"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !revised.isEmpty else {
                throw Malformed(detail: "amend with no usable revised_brief: \(slice)")
            }
            return .amend(brief: revised)
        case "cancel": return .cancel
        case "unrelated": return .unrelated
        case "unclear": return .unclear
        default: throw Malformed(detail: "unrecognised decision \(decision)")
        }
    }
}
