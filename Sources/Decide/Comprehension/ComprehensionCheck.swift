import Foundation
import Base

// The explain-it-back check fires only before a merge or an implement dispatch. Trigger and
// questions are one call; the grader is separate because it runs later, per answer.

/// A `String` raw value because `RenderRouting.channel(for:session:)` takes the gap as text.
public enum ComprehensionGap: String, Sendable, Equatable, CaseIterable {
    /// A brief that merges a change which already exists.
    case merge
    /// A brief that builds something the conversation has already settled.
    case implement
}

/// `.none` is the common answer; the check is not run on every brief.
public enum ComprehensionTrigger: Sendable, Equatable {
    case none
    case check(gap: ComprehensionGap, questions: [String])
}

/// Says whether a gated occasion has arrived and what to ask. A thrown error means no check (traced). `prior` is the person's committed `Reveal` prediction on this board, `nil` leaves the call unchanged.
public protocol ComprehensionTriggering: Sendable {
    func check(brief: String, evidence: String,
               prior: ComprehensionCheck.Prior?) async throws -> ComprehensionTrigger
}

public enum ComprehensionGrade: Sendable, Equatable {
    case passed
    /// One short phrase completing "you didn't mention …": it is read back to the person.
    case failed(missing: String)
    /// The person says the grade was wrong; their judgement wins and the dispatch is released.
    case disputed
}

/// A thrown error means hold and say so: the question was already asked aloud.
public protocol ComprehensionGrading: Sendable {
    func grade(brief: String, question: String, evidence: String,
               reply: String) async throws -> ComprehensionGrade
}

/// Prompts live here so tests can pin them; `CanvasMac` cannot be imported by a test target.
extension ComprehensionCheck {

    /// At most two questions by voice.
    public static let maximumQuestions = 2

    // MARK: - The rubrics

    /// Not a keyword list: merge and implement requests share no vocabulary.
    public static let triggerInstructions = """
        You are deciding whether a hands-free voice assistant should ask the \
        person to explain something out loud before it sends work to a \
        coding agent. You are given the BRIEF it is about to send and the \
        CONVERSATION the brief came out of.

        There are exactly two occasions for a check. Everything else is none.

        merge — the brief lands a change that already exists: merging a pull \
        request or a branch, landing a reviewed change, shipping what has \
        already been written.
        implement — the brief builds something this conversation has already \
        worked out. The plan has to be IN the conversation you were given; a \
        fresh request nobody has discussed is none.
        none — everything else. Read-only look-ups, small edits nobody \
        planned, anything the conversation has not already settled, and \
        anything you are unsure about.

        Do not pattern-match on individual words. "Land it", "put that PR \
        in" and "ship the branch" are all merge and share no vocabulary; \
        "let's do it then", said after a plan, is implement and contains \
        none of the word implement.

        When you answer merge or implement, write the questions the person \
        should answer aloud — exactly ONE for merge, at most TWO for \
        implement. Every question must be answerable in a sentence or two \
        from what the conversation actually contains, and must be about what \
        the change DOES or what it would break, never about its wording. \
        Never ask something the conversation does not answer: an \
        unanswerable question grades as a failure and holds work that was \
        fine.

        You may be given one last line, of the form "Before, asked '<a \
        question>', they answered '<their answer>' (right|wrong)." That is a \
        prediction this person already committed to on the board. Build your \
        question on it rather than beside it: if they were wrong, ask what \
        they would have to believe for their answer to have been right, or \
        what the real one changes about the work being sent; if they were \
        right, ask what the answer would be under the condition the change \
        alters. Never read their answer back to them as a correction, never \
        ask the same question again, and never mention that they were asked \
        before. With no such line, ask as you otherwise would.

        Respond with ONLY one JSON object, no other text, in exactly one of \
        these shapes:
        {"trigger": "none"}
        {"trigger": "merge", "questions": ["<one question>"]}
        {"trigger": "implement", "questions": ["<question>", "<question>"]}
        """

    /// The load-bearing rule separates a dispute ("no, that's right") from a concession ("no, you're right").
    public static let graderInstructions = """
        You are grading a person's spoken answer to a comprehension question \
        in a hands-free voice assistant. They are about to send work to a \
        coding agent and were asked to say, out loud, what it does. You are \
        given the BRIEF, the QUESTION they were asked, the EVIDENCE the \
        question was built from, and their REPLY.

        Spoken English is loose, unfinished and full of hesitation. Grade \
        the understanding, never the phrasing, and never require the words \
        the evidence happened to use.

        passed — the reply shows they know what the change does and what it \
        touches, however roughly they said it.
        failed — a real gap: they named the wrong thing, described different \
        work, or left out something that decides whether this is safe to \
        send.
        disputed — ONLY when the question puts a missing phrase back to them \
        and the reply asserts they already covered it, or that the phrase is \
        not true of the change: "no, that's right", "I did say that", "no, \
        it doesn't do that". Their judgement wins over yours.

        A reply that CONCEDES — "no, you're right", "fair enough", "I \
        missed that" — is a failed, not a disputed. The two look almost \
        identical in English and mean opposite things, so read what they are \
        agreeing with, not whether they said no.

        If you genuinely cannot tell, answer failed: a check that passes on \
        doubt is not a check, and the person can simply say it again.

        Respond with ONLY one JSON object, no other text, in exactly one of \
        these shapes:
        {"grade": "passed"}
        {"grade": "failed", "missing": "<a short phrase completing \
        'you didn't mention ...'>"}
        {"grade": "disputed"}

        Examples of the phrase: "that it also drops the cache", "which \
        branch it lands on", "that the migration is not reversible".
        """

    // MARK: - What the trigger is asked

    /// With no prior it is byte-identical to the plain trigger message.
    public static func triggerMessage(brief: String, evidence: String, prior: Prior?) -> String {
        let base = "Brief: \(brief)\n\nConversation:\n\(evidence)"
        guard let prior else { return base }
        return base + "\n\n" + priorLine(prior)
    }

    /// One line, last, in the person's own words; the trigger is on the dispatch's critical path.
    public static func priorLine(_ prior: Prior) -> String {
        "Before, asked '\(prior.question)', they answered '\(prior.choice)' "
            + "(\(prior.correct ? "right" : "wrong"))."
    }

    // MARK: - What the person hears

    /// The implement preamble says why it asks before it asks; the merge one is shorter.
    public static func preamble(for gap: ComprehensionGap) -> String {
        switch gap {
        case .merge: return "Before that goes in —"
        case .implement: return "Okay — to make sure we're on the same page, I have a couple of questions."
        }
    }

    /// Asked once, never in a loop; a second failure holds the dispatch.
    public static func missedQuestion(_ missing: String) -> String {
        "You didn't mention \(stripTerminator(missing)). Did I miss it?"
    }

    /// Re-ask for a first-reply `disputed`: a dispute only counts after a miss, and no phrase is named because none was.
    public static let unheardQuestion = "I didn't hear what the change does. What does it do?"

    public static let heldSentence = "I'll hold that until we've talked it through."

    /// Said aloud: the question was asked, so silence would hide that the check did nothing.
    public static let couldNotCheckSentence = "I couldn't check that answer, so I'm holding it."

    /// PocketTTS re-punctuates, so a mid-sentence phrase must not bring its own full stop.
    private static func stripTerminator(_ text: String) -> String {
        var out = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = out.last, last == "." || last == "!" || last == "?" {
            out.removeLast()
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}
