import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose

/// One spoken line per answer.
@Suite("AnswerAnnouncement")
struct AnswerAnnouncementTests {

    private static let run = "6bbdc88a-8e0d-49fb-b650-6a797766c7cc"
    private static let job = "160255CD-105D-40C2-9281-8CBA97DDD3F7"
    private static let summary = "Generative UI here — the VOI-28 system — has an authoring coordinator."
    private static let document = "Generative UI is VOI-28: Swift streams openui-lang into a canvas island."

    /// Authoring switched off, no board, no credential — `FollowUpDriver` returns no job, and the look-up's
    /// summary is the answer's only line, exactly as it was before this ticket.
    @Test("with no authoring job behind it, the look-up's summary is spoken")
    func lookupAloneSpeaks() {
        var subject = AnswerAnnouncement()
        let decision = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: nil)
        #expect(decision == .speak(Self.summary, chosen: .lookup, run: Self.run))
        #expect(decision.line == Self.summary)
        #expect(decision.trace == "announcement chosen=lookup run=\(Self.run)")
    }

    @Test("a document with no spoken line of its own releases the held summary")
    func fallbackReleasesTheHeldSummary() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)

        let landed = subject.authoringLanded(job: Self.job, spoken: AuthoringRunner.fallbackSpoken)
        #expect(landed.line == Self.summary)
        #expect(landed.trace == "announcement chosen=lookup run=\(Self.run) — document had no spoken line")
    }

    /// An empty line is the same case: there is nothing the document said.
    @Test("a document with an empty spoken line releases the held summary")
    func emptyDocumentLineReleasesTheHeldSummary() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)
        #expect(subject.authoringLanded(job: Self.job, spoken: "   ").line == Self.summary)
    }

    /// With nothing held there is nothing better to say, so the fallback is spoken exactly as before —
    /// silence would be worse than a dull line.
    @Test("with nothing held, the document's fallback line is still spoken")
    func fallbackWithNothingHeld() {
        var subject = AnswerAnnouncement()
        let landed = subject.authoringLanded(job: Self.job, spoken: AuthoringRunner.fallbackSpoken)
        #expect(landed == .speak(AuthoringRunner.fallbackSpoken, chosen: .document, run: nil))
    }

    @Test("a look-up with a document coming says nothing, and the document's line is the one line")
    func documentWinsOverLookup() {
        var subject = AnswerAnnouncement()
        let held = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)
        #expect(held == .held(run: Self.run))
        #expect(held.line == nil, "nothing is spoken for the look-up itself")
        #expect(held.trace == "announcement held=lookup run=\(Self.run) — the document will speak")

        let landed = subject.authoringLanded(job: Self.job, spoken: Self.document)
        #expect(landed == .speak(Self.document, chosen: .document, run: Self.run))
        #expect(landed.trace == "announcement chosen=document run=\(Self.run)")
    }

    /// The held summary is not lost when the document never arrives.
    @Test("a job that fails releases the summary it was holding, and says the write-up did not happen")
    func failureReleasesTheHeldSummary() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)

        let released = subject.authoringFailed(job: Self.job)
        #expect(released == .speak(Self.summary + " " + AnswerAnnouncement.couldNotWriteUp,
                                   chosen: .lookup, run: Self.run))
        #expect(released?.trace == "announcement chosen=lookup run=\(Self.run)")
    }

    /// An authoring job that failed after its retry left an island reading "the model returned nothing" and a
    /// voice that said only the look-up's summary — so a person listening, and not watching, heard an
    /// ordinary answer and never learnt the write-up was missing.
    @Test("the failure is heard, not only seen: the released summary ends by saying the write-up did not happen")
    func aFailedWriteUpIsSaidAloud() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)

        let line = subject.authoringFailed(job: Self.job)?.line
        #expect(line?.hasSuffix("I couldn't write that up.") == true)
        #expect(line?.hasPrefix(Self.summary) == true,
                "the answer still comes first — the failure is a postscript, not a replacement")
    }

    /// A look-up with no document coming says its summary and stops.
    @Test("a look-up that was never going to be written up says no such thing")
    func nothingIsSaidAboutAWriteUpThatWasNeverStarted() {
        var subject = AnswerAnnouncement()
        let decision = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: nil)
        #expect(decision.line == Self.summary)
    }

    /// A job with no look-up behind it — a `.followUp` click, a `.work` run.
    @Test("a failure with nothing held leaves the caller's own failure sentence alone")
    func failureWithNothingHeld() {
        var subject = AnswerAnnouncement()
        #expect(subject.authoringFailed(job: Self.job) == nil)
    }

    @Test("a document with no look-up behind it still speaks, with no run to name")
    func documentWithNoLookup() {
        var subject = AnswerAnnouncement()
        let landed = subject.authoringLanded(job: Self.job, spoken: Self.document)
        #expect(landed == .speak(Self.document, chosen: .document, run: nil))
        #expect(landed.trace == "announcement chosen=document run=none")
    }

    /// A held summary is released exactly once. A second callback for the same job — the shape
    /// `FollowUpDriver.authoredRuns` exists to stop one layer up — must not produce a second utterance.
    @Test("a held summary is released once, however often the job reports")
    func releasedOnlyOnce() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)
        #expect(subject.authoringFailed(job: Self.job) != nil)
        #expect(subject.authoringFailed(job: Self.job) == nil)

        var other = AnswerAnnouncement()
        _ = other.lookupAnswered(run: Self.run, spoken: Self.summary, authoringJob: Self.job)
        _ = other.authoringLanded(job: Self.job, spoken: Self.document)
        #expect(other.authoringFailed(job: Self.job) == nil,
                "the document already spoke; the summary it replaced is gone")
    }

    /// Two look-ups can be in flight at once — the whole point of dispatching work and carrying on talking.
    @Test("two answers in flight do not cross")
    func twoAnswersInFlight() {
        var subject = AnswerAnnouncement()
        _ = subject.lookupAnswered(run: "run-a", spoken: "Summary A.", authoringJob: "job-a")
        _ = subject.lookupAnswered(run: "run-b", spoken: "Summary B.", authoringJob: "job-b")

        #expect(subject.authoringFailed(job: "job-b")
                == .speak("Summary B. " + AnswerAnnouncement.couldNotWriteUp,
                          chosen: .lookup, run: "run-b"))
        #expect(subject.authoringLanded(job: "job-a", spoken: "Document A.")
                == .speak("Document A.", chosen: .document, run: "run-a"))
    }

    /// Nothing to hold is nothing to release: an empty summary goes straight through to the caller, whose own
    /// "never silence" fallbacks handle it.
    @Test("an empty look-up summary is never held")
    func emptySummaryIsNotHeld() {
        var subject = AnswerAnnouncement()
        let decision = subject.lookupAnswered(run: Self.run, spoken: "   ", authoringJob: Self.job)
        #expect(decision == .speak("   ", chosen: .lookup, run: Self.run))
        #expect(subject.authoringFailed(job: Self.job) == nil)
    }

    // MARK: -: the agent can say it is done

    /// An amendment that closed its thread speaks the document's own line, then the fixed closing sentence,
    /// in the same utterance.
    @Test("a closed amendment speaks the document's line, then the closing sentence, once")
    func closedAmendmentSpeaksTheClosingSentence() {
        var subject = AnswerAnnouncement()
        let landed = subject.authoringLanded(job: Self.job, spoken: Self.document, closed: true)
        #expect(landed == .speak(Self.document + " " + AnswerAnnouncement.wholePicture,
                                 chosen: .document, run: nil))
        #expect(landed.line == Self.document + " " + AnswerAnnouncement.wholePicture)
    }

    /// An amendment that did not close — or any other document landing — says only its own line, exactly as
    /// before this ticket.
    @Test("an open amendment says only the document's line")
    func openAmendmentSaysOnlyTheDocumentLine() {
        var subject = AnswerAnnouncement()
        let landed = subject.authoringLanded(job: Self.job, spoken: Self.document, closed: false)
        #expect(landed == .speak(Self.document, chosen: .document, run: nil))

        // `closed` defaults to false, so every caller from before this ticket is unaffected.
        var defaulted = AnswerAnnouncement()
        #expect(defaulted.authoringLanded(job: Self.job, spoken: Self.document)
                == .speak(Self.document, chosen: .document, run: nil))
    }

    /// Joining `spoken + " " + wholePicture` with an empty `spoken` left a leading space nobody would ever
    /// say out loud the same way.
    @Test("a closed amendment with nothing else to say speaks only the closing sentence, no leading space")
    func closedAmendmentWithEmptySpokenHasNoLeadingSpace() {
        var subject = AnswerAnnouncement()
        let landed = subject.authoringLanded(job: Self.job, spoken: "", closed: true)
        #expect(landed == .speak(AnswerAnnouncement.wholePicture, chosen: .document, run: nil))
    }

    // MARK: - The closed-lookup, extracted and tested directly

    /// The decision behind `AppModel`'s `authoring.onComplete` wiring, pulled out of a five-level optional
    /// chain plus a `.last(where:)` in a file with no test target, into a pure function here: `jobID`'s own
    /// amendment closed the thread it answered.
    @Test("closedByAgent is true when the job's own amendment closed")
    func closedByAgentTrueForTheJobsOwnClosedAmendment() {
        let document = IslandDocument(
            source: .authored(jobID: UUID(), model: "m"),
            amendments: [.init(jobID: "job-1", question: "q", anchorBlockID: nil, revision: 1,
                               at: Date(timeIntervalSince1970: 0), closedByAgent: true)]
        )
        #expect(AnswerAnnouncement.closedByAgent(in: document, forJob: "job-1") == true)
    }

    @Test("closedByAgent is false when the job's own amendment did not close")
    func closedByAgentFalseForAnOpenAmendment() {
        let document = IslandDocument(
            source: .authored(jobID: UUID(), model: "m"),
            amendments: [.init(jobID: "job-1", question: "q", anchorBlockID: nil, revision: 1,
                               at: Date(timeIntervalSince1970: 0), closedByAgent: false)]
        )
        #expect(AnswerAnnouncement.closedByAgent(in: document, forJob: "job-1") == false)
    }

    /// A missing island or document — the board closed, the island was never minted — answers `false`, the
    /// same as an amendment that never closed.
    @Test("closedByAgent is false when the document is missing")
    func closedByAgentFalseForAMissingDocument() {
        #expect(AnswerAnnouncement.closedByAgent(in: nil, forJob: "job-1") == false)
    }

    /// The review's own named case: two amendments land on one island, one after another. The second job must
    /// not inherit the first's `closedByAgent` just because it is "the amendment on this island" — each is
    /// read by ITS OWN job id, never "the last one".
    @Test("a second amendment on the same island does not inherit the first's closedByAgent")
    func secondAmendmentDoesNotInheritTheFirstsClosed() {
        let document = IslandDocument(
            source: .authored(jobID: UUID(), model: "m"),
            amendments: [
                .init(jobID: "job-1", question: "first question", anchorBlockID: nil, revision: 1,
                      at: Date(timeIntervalSince1970: 0), closedByAgent: true),
                .init(jobID: "job-2", question: "second question", anchorBlockID: nil, revision: 2,
                      at: Date(timeIntervalSince1970: 60), closedByAgent: false),
            ]
        )
        #expect(AnswerAnnouncement.closedByAgent(in: document, forJob: "job-1") == true)
        #expect(AnswerAnnouncement.closedByAgent(in: document, forJob: "job-2") == false)
    }

    /// An island built from the voice turn's own answer read its SPOKEN line aloud after the voice had
    /// already said the answer.
    @Test("an island from a voice-turn answer lands silently")
    func voiceTurnIslandLandsSilently() {
        var subject = AnswerAnnouncement()
        let decision = subject.authoringLanded(job: Self.job, spoken: Self.document, voiceSaid: true)
        #expect(decision == .alreadySpoken(job: Self.job))
        #expect(decision.line == nil)
    }

    @Test("a background-agent island still speaks its SPOKEN line")
    func backgroundIslandStillSpeaks() {
        var subject = AnswerAnnouncement()
        let decision = subject.authoringLanded(job: Self.job, spoken: Self.document)
        #expect(decision == .speak(Self.document, chosen: .document, run: nil))
    }

    @Test("a voice-turn island that closed its thread says only the closing sentence")
    func voiceTurnIslandClosedSaysOnlyTheClosing() {
        var subject = AnswerAnnouncement()
        let decision = subject.authoringLanded(job: Self.job, spoken: Self.document, closed: true, voiceSaid: true)
        #expect(decision.line == AnswerAnnouncement.wholePicture)
    }
}
