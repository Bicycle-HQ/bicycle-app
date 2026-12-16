import Foundation
import Testing
@testable import Base
@testable import Decide

// VOI-53 — the two rubrics and the router, pinned.
//
// The prompts are the MECHANISM, not documentation: `ComprehensionCheck`'s
// two `static let`s are what decide whether a merge is checked at all and
// whether an answer counts. They live in `CanvasCore` for
// `Irreversibility.classifierInstructions`' reason — `CanvasMac` is an
// executable target no test target can import — so this file is the only
// place a quiet softening of either rule can be caught.

/// Records what it was asked and what it answered, from outside any actor.
private final class TraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    func note(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
}

@Suite("VOI-53 — the comprehension rubrics and the gap router")
struct ComprehensionCheckTests {

    // MARK: - The trigger rubric

    @Test("the trigger rubric names both gated occasions and nothing else")
    func triggerRubricNamesExactlyTheTwoTriggers() {
        let rubric = ComprehensionCheck.triggerInstructions
        #expect(rubric.contains("merge"))
        #expect(rubric.contains("implement"))
        #expect(rubric.contains("none"))
        // The scope line, in the rubric itself: a plan that is not in the
        // conversation is not the implement trigger. Without this the seam
        // fires on every fresh request and becomes the always-on loop the
        // ticket's M5 scope excludes.
        #expect(rubric.contains("has to be IN the conversation"),
                "the implement trigger has to be anchored to a plan already discussed")
    }

    /// The reason this is a model call and not a `Set<String>`, stated
    /// inside the prompt so the model is told not to do the wrong thing —
    /// `DispatchPolicy.swift`'s argument, applied to a different judgement.
    @Test("the trigger rubric forbids keyword matching, with the examples that break one")
    func triggerRubricForbidsKeywordMatching() {
        let rubric = ComprehensionCheck.triggerInstructions
        #expect(rubric.contains("Do not pattern-match on individual words"))
        #expect(rubric.contains("Land it"), "the merge examples must share no vocabulary")
        #expect(rubric.contains("let's do it then"),
                "the implement example must not contain the word implement")
    }

    @Test("the trigger rubric asks for at most two questions, and refuses unanswerable ones")
    func triggerRubricBoundsTheQuestions() {
        let rubric = ComprehensionCheck.triggerInstructions
        #expect(rubric.contains("at most TWO"))
        #expect(rubric.contains("exactly ONE for merge"))
        #expect(rubric.contains("Never ask something the conversation does not answer"),
                "an unanswerable question grades as a failure and holds work that was fine")
        #expect(ComprehensionCheck.maximumQuestions == 2)
    }

    // MARK: - The grading rubric

    @Test("the grading rubric names all three grades and asks for a one-phrase miss")
    func graderRubricNamesThreeGrades() {
        let rubric = ComprehensionCheck.graderInstructions
        #expect(rubric.contains("passed"))
        #expect(rubric.contains("failed"))
        #expect(rubric.contains("disputed"))
        // The shape of `missing` is stated twice — in the rule and in the
        // examples — because it is read back to the person verbatim.
        #expect(rubric.contains("you didn't mention"))
        #expect(rubric.contains("Examples of the phrase:"))
    }

    /// The load-bearing sentence in the whole file. "No, that's right" and
    /// "no, you're right" differ by one word and mean opposite things; a
    /// grader that collapses them either releases every merge someone
    /// grumbled at or holds every one they conceded.
    @Test("the grading rubric separates a dispute from a concession, by name")
    func graderRubricSeparatesDisputeFromConcession() {
        let rubric = ComprehensionCheck.graderInstructions
        #expect(rubric.contains("no, that's right"), "the dispute example")
        #expect(rubric.contains("no, you're right"), "the concession example")
        #expect(rubric.contains("CONCEDES"))
        #expect(rubric.contains("Their judgement wins over yours"))
    }

    @Test("the grading rubric grades understanding, not phrasing, and fails on doubt")
    func graderRubricGradesUnderstandingAndFailsOnDoubt() {
        let rubric = ComprehensionCheck.graderInstructions
        #expect(rubric.contains("Grade the understanding, never the phrasing"))
        #expect(rubric.contains("If you genuinely cannot tell, answer failed"),
                "a check that passes on doubt is not a check")
    }

    // MARK: - What the person hears

    @Test("the implement preamble is the ruling's own sentence")
    func implementPreambleIsTheRulingsSentence() {
        #expect(ComprehensionCheck.preamble(for: .implement)
                == "Okay — to make sure we're on the same page, I have a couple of questions.")
    }

    /// A merge check asks one question and the person has just said "merge
    /// it", so the frame is a phrase, not a paragraph — the same rule
    /// `ConfirmationGate.spokenRequest` is written to: every extra word is
    /// one they are stuck listening to.
    @Test("the merge preamble is shorter than the implement one")
    func mergePreambleIsShort() {
        #expect(ComprehensionCheck.preamble(for: .merge).count
                < ComprehensionCheck.preamble(for: .implement).count)
        #expect(!ComprehensionCheck.preamble(for: .merge).isEmpty)
    }

    /// PocketTTS re-punctuates what it is handed, so a phrase that arrives
    /// with its own full stop must not acquire a second one mid-sentence —
    /// `ConfirmationGate.stripTerminator`'s rule, reused.
    @Test("a missing phrase that ends in a full stop does not stutter when read back")
    func missedQuestionDoesNotDoublePunctuate() {
        #expect(ComprehensionCheck.missedQuestion("that it also drops the cache")
                == "You didn't mention that it also drops the cache. Did I miss it?")
        #expect(ComprehensionCheck.missedQuestion("that it also drops the cache.")
                == "You didn't mention that it also drops the cache. Did I miss it?")
        #expect(!ComprehensionCheck.missedQuestion("the cache..").contains(".."))
    }

    /// What is put back when a grade arrives that has nothing to dispute yet.
    /// It names no phrase, because the grader named none — it asks the same
    /// thing again, which is what an ordinary answer that did not pass earns.
    @Test("the unheard re-ask asks again without claiming the person missed anything")
    func unheardQuestionAsksAgain() {
        #expect(ComprehensionCheck.unheardQuestion == "I didn't hear what the change does. What does it do?")
        #expect(!ComprehensionCheck.unheardQuestion.contains("You didn't mention"),
                "nothing was named as missing, so nothing is put to them as missing")
    }

    // MARK: - The router (channel before format)

    @Test("the two gated gaps route to voice; everything else gets no channel at all")
    func gatedGapsRouteToVoice() async {
        let router = GatedGapRouter(trace: { _ in })
        #expect(await router.channel(for: "merge", session: "s") == .voice)
        #expect(await router.channel(for: "implement", session: "s") == .voice)
        // `Channel.none` is the most common correct answer in the whole
        // system (see `Channel`'s own doc comment) — everything that is not
        // one of the two gated gaps produces nothing at all.
        #expect(await router.channel(for: "askedAbout", session: "s") == Channel.none)
        #expect(await router.channel(for: "", session: "s") == Channel.none)
        #expect(await router.channel(for: "MERGE", session: "s") == Channel.none,
                "the gap is a raw value, not a fuzzy match")
    }

    /// A switched-off check is a gap with no channel. Reading the settings
    /// here rather than in the gate keeps one reader for "does this gap get
    /// a channel at all".
    @Test("a switched-off check is a gap with no channel, per gap independently")
    func settingsAreReadInTheRouter() async {
        let mergeOff = GatedGapRouter(mergeEnabled: false, implementEnabled: true, trace: { _ in })
        #expect(await mergeOff.channel(for: "merge", session: "s") == Channel.none)
        #expect(await mergeOff.channel(for: "implement", session: "s") == .voice)

        let implementOff = GatedGapRouter(mergeEnabled: true, implementEnabled: false, trace: { _ in })
        #expect(await implementOff.channel(for: "merge", session: "s") == .voice)
        #expect(await implementOff.channel(for: "implement", session: "s") == Channel.none)
    }

    /// The ticket's own acceptance line: the decision is on the log BEFORE a
    /// word is spoken. The router traces before it returns, and the gate
    /// speaks only after it returns, so the ordering is structural rather
    /// than a matter of where a call was put.
    @Test("the router traces its decision, gap and channel named, before answering")
    func routerTracesTheDecision() async {
        let traces = TraceBox()
        let router = GatedGapRouter(trace: { traces.note($0) })

        _ = await router.channel(for: "merge", session: "sess-1")
        _ = await router.channel(for: "implement", session: "sess-1")
        _ = await router.channel(for: "whatever", session: "sess-1")

        #expect(traces.lines.count == 3, "every routing decision is traced, including the none")
        #expect(traces.lines[0].contains("channel=voice"))
        #expect(traces.lines[0].contains("gap=merge"))
        #expect(traces.lines[0].contains("session=sess-1"))
        #expect(traces.lines[1].contains("channel=voice"))
        #expect(traces.lines[1].contains("gap=implement"))
        // A gap that gets no channel still leaves a line: an absent trace and
        // a `Channel.none` decision would be indistinguishable in a log.
        #expect(traces.lines[2].contains("channel=none"))
        #expect(traces.lines[2].contains("gap=whatever"))
    }

    @Test("a switched-off gap traces as none rather than not at all")
    func switchedOffGapIsStillTraced() async {
        let traces = TraceBox()
        let router = GatedGapRouter(mergeEnabled: false, trace: { traces.note($0) })
        _ = await router.channel(for: "merge", session: "sess-2")
        #expect(traces.lines == ["channel=none gap=merge session=sess-2"])
    }
}

// VOI-137 — the prior. What the person already committed to on the board,
// laid into the check's own prompt as one line.
//
// The check has never known anything about the person it is checking. R4
// gives it one fact it can actually use: a `Reveal` on the board asked them
// to predict something and they answered it, right or wrong. The question
// built on that is a different question — it can pick up where the reveal
// left off instead of starting from nothing.
//
// The message is assembled by a pure function rather than inside
// `LiveComprehensionTrigger`, for this file's own reason: `CanvasMac` is an
// executable target no test can import, and a prompt written there is a
// mechanism nothing can pin.
@Suite("VOI-137 — the check reads the board's last guess")
struct ComprehensionPriorTests {

    /// A board with no guess on it gets byte-for-byte the message the trigger
    /// has always been sent. This is the whole of "unchanged when there is no
    /// guess": not "similar", identical.
    @Test("with no prior, the trigger's message is what it always was")
    func messageWithoutPriorIsUnchanged() {
        #expect(ComprehensionCheck.triggerMessage(brief: "merge the PR", evidence: "You: land it", prior: nil)
                == "Brief: merge the PR\n\nConversation:\nYou: land it")
    }

    @Test("a wrong guess is laid in as one line, last")
    func messageWithAWrongPrior() {
        let prior = ComprehensionCheck.Prior(
            question: "Out of everyone who tests positive, what share actually has it?",
            choice: "About 1 in 2", correct: false
        )
        let message = ComprehensionCheck.triggerMessage(brief: "merge the PR", evidence: "You: land it",
                                                        prior: prior)
        #expect(message.hasPrefix("Brief: merge the PR\n\nConversation:\nYou: land it"))
        #expect(message.hasSuffix(
            "\n\nBefore, asked 'Out of everyone who tests positive, what share actually has it?', "
            + "they answered 'About 1 in 2' (wrong)."
        ), "\(message)")
    }

    @Test("a right guess reads as right")
    func messageWithARightPrior() {
        let prior = ComprehensionCheck.Prior(question: "What share?", choice: "About 1 in 6", correct: true)
        #expect(ComprehensionCheck.priorLine(prior)
                == "Before, asked 'What share?', they answered 'About 1 in 6' (right).")
    }

    /// The line is only worth sending if the rubric tells the model what to
    /// do with it. Without that sentence the prior is one more thing in the
    /// prompt the model may ignore.
    @Test("the trigger rubric tells the model to build its question on the prior")
    func triggerRubricNamesThePrior() {
        let rubric = ComprehensionCheck.triggerInstructions
        #expect(rubric.contains("Before, asked"), "the rubric never names the line it is given")
        #expect(rubric.lowercased().contains("build"), "the rubric never says to build on it")
    }
}
