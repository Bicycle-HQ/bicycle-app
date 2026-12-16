import Testing
@testable import Base
@testable import Runtime
@testable import Work

/// TC3: *"Trigger a completion while deliberately mid-sentence — it must not interrupt, and must not be
/// dropped either. It arrives at the next gap."*
@Suite("Completion announcements defer rather than drop")
struct CompletionAnnouncerTests {

    // MARK: - The regression this type exists for

    @Test("a completion that lands mid-sentence is held, then spoken at the next gap")
    func heldWhileHearingAndReleasedOnListening() {
        var announcer = CompletionAnnouncer()

        // The person is mid-utterance when the agent finishes.
        let immediate = announcer.submit(.init(full: "That task is complete."), state: .hearing("so the thing is"))
        #expect(immediate.isEmpty, "it must not interrupt someone who is still talking")
        #expect(announcer.pendingCount == 1, "and it must not be thrown away either")

        // Still not a gap: the model is now working on what they said.
        #expect(announcer.stateChanged(to: .thinking).isEmpty)
        #expect(announcer.stateChanged(to: .speaking).isEmpty)
        #expect(announcer.pendingCount == 1)

        // The turn ends.
        #expect(announcer.stateChanged(to: .listening) == ["That task is complete."])
        #expect(announcer.pendingCount == 0, "released exactly once")

        // And it does not repeat on every subsequent quiet moment.
        #expect(announcer.stateChanged(to: .listening).isEmpty)
    }

    @Test("a completion that lands during a gap is spoken immediately")
    func spokenImmediatelyWhenAlreadyListening() {
        var announcer = CompletionAnnouncer()
        #expect(announcer.submit(.init(full: "The session finished."), state: .listening) == ["The session finished."])
        #expect(announcer.pendingCount == 0)
    }

    @Test("several completions queued behind one long turn all arrive, in order")
    func multipleHeldAnnouncementsPreserveOrder() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "first"), state: .thinking)
        _ = announcer.submit(.init(full: "second"), state: .speaking)
        _ = announcer.submit(.init(full: "third"), state: .hearing(""))

        // One string, not three: the collapse rule.
        let spoken = announcer.stateChanged(to: .listening)
        #expect(spoken.count == 1)
        let text = spoken.first ?? ""
        #expect(text.contains("first"))
        #expect(text.contains("second"))
        #expect(text.contains("third"))
        let positions = ["first", "second", "third"].compactMap { text.range(of: $0)?.lowerBound }
        #expect(positions == positions.sorted(), "oldest first, as they arrived")
    }

    @Test("a confirmation in flight is not a gap — an irreversible question must not be talked over")
    func confirmingIsNotAGap() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "done"), state: .thinking)
        #expect(announcer.stateChanged(to: .confirming(ConfirmationPrompt(brief: "delete the auth module"))).isEmpty,
                "the person is being asked to approve a repo write; nothing else speaks over that")
        #expect(announcer.pendingCount == 1)
        #expect(announcer.stateChanged(to: .listening) == ["done"])
    }

    // MARK: - Not leaking across conversations

    @Test("ending the conversation discards what was never spoken, rather than replaying it later")
    func offClearsPending() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "done"), state: .thinking)
        #expect(announcer.stateChanged(to: .off).isEmpty)
        #expect(announcer.pendingCount == 0,
                "a held announcement belongs to the conversation it arrived in")

        // A brand new conversation must not inherit it.
        #expect(announcer.stateChanged(to: .listening).isEmpty)
    }

    // MARK: - Which cards are worth announcing at all

    // His words: *"what I would ideally like is one small sentence: what happened?"*

    @Test("a finished card is announced with the digest's own first sentence")
    func announcementUsesTheDigestSummary() {
        let digest = Self.digest(.completed,
                                 summary: "Added a retry to the upload path. It backs off exponentially.")
        let announcement = CompletionAnnouncer.text(for: .ready(digest))

        // The FIRST sentence only.
        #expect(announcement?.full == "Added a retry to the upload path.")
        #expect(announcement?.headline == "Added a retry to the upload path.")
        #expect(CompletionAnnouncer.headline(for: .ready(digest)) == "Added a retry to the upload path.")
    }

    @Test("a summary with no sentence break is cut at the cap and ellipsized")
    func headlineIsCapped() {
        let long = String(repeating: "supercalifragilistic ", count: 20)
        let headline = CompletionAnnouncer.headline(for: .ready(Self.digest(.completed, summary: long)))
        #expect((headline?.count ?? 0) <= CompletionAnnouncer.maxHeadlineSentenceCharacters)
        #expect(headline?.hasSuffix("…") == true, "a cut sentence must show that it was cut")
        #expect(headline?.hasPrefix("supercalifragilistic supercalifragilistic") == true)
    }

    @Test("a status short of completed names itself, and a real blocker is spoken")
    func partialNamesItselfAndSpeaksTheBlocker() {
        let digest = Self.digest(.partial,
                                 summary: "Wired the retry, but the tests do not run.",
                                 changes: ["Upload.swift: retry with backoff"],
                                 blockers: ["The test target does not build."])
        #expect(CompletionAnnouncer.text(for: .ready(digest))?.full
                == "Wired the retry, but the tests do not run — reported partial. "
                + "Blocked: The test target does not build.")
        // The spoken headline stays the plain sentence — the clause and the blocker are detail for when this
        // is the only thing being said.
        #expect(CompletionAnnouncer.text(for: .ready(digest))?.headline
                == "Wired the retry, but the tests do not run.")
    }

    @Test("a blocker list that only says 'none' is not spoken as a blocker")
    func emptyBlockersAreNotSpoken() {
        // `DigestExtractor`'s schema requires at least one entry in every array, so "there were none" arrives
        // as prose, never as [].
        let digest = Self.digest(.completed, summary: "Renamed the module.", blockers: ["None."])
        #expect(CompletionAnnouncer.text(for: .ready(digest))?.full == "Renamed the module.")
    }

    @Test("a turn that was asked for nothing is not announced as 'reported unknown'")
    func nothingAskedIsSpokenPlainly() {
        let digest = Self.digest(.unknown,
                                 summary: "User sent a greeting; assistant greeted back and asked what was needed.",
                                 changes: ["No files were changed."],
                                 blockers: ["None."])
        #expect(CompletionAnnouncer.text(for: .ready(digest))?.full
                == "User sent a greeting; assistant greeted back and asked what was needed.")
    }

    @Test("a card whose digest carries no prose falls back to pointing at the card")
    func noDigestProseFallsBack() {
        #expect(CompletionAnnouncer.text(for: .ready(Self.digest(.completed, summary: "   ")))?.full
                == "That task is complete. I added the result to the board.")
        #expect(CompletionAnnouncer.text(for: .ready(Self.digest(.partial, summary: "")))?.full
                == "The session finished. Check the outcome card for the result.")
        #expect(CompletionAnnouncer.headline(for: .ready(Self.digest(.partial, summary: ""))) == nil,
                "there is no sentence to put in a notification body either")
    }

    @Test("still working, or gone wrong: nothing is said out loud")
    func unfinishedAndFailedStaySilent() {
        // A failure belongs on the card where it can be read, not spoken into a room.
        #expect(CompletionAnnouncer.text(for: .extracting) == nil)
        #expect(CompletionAnnouncer.text(for: .interrupted("Canvas quit")) == nil)
        #expect(CompletionAnnouncer.headline(for: .extracting) == nil)
    }

    private static func digest(
        _ status: CompletionStatus,
        summary: String = "Added a retry to the upload path.",
        changes: [String] = ["Upload.swift: retry with backoff"],
        blockers: [String] = ["None."]
    ) -> Digest {
        Digest(
            summary: summary,
            changes: changes,
            verification: "ran the upload tests",
            nextSteps: ["Nothing pending."],
            blockers: blockers,
            completionStatus: status,
            verificationStatus: .verifiedByEvidence,
            evidence: ["Tests/UploadTests.swift:41"]
        )
    }
}

@Suite("Reinstating announcements that could not be spoken")
struct CompletionAnnouncerReinstateTests {

    /// The caller releases on `.listening`, then awaits the speech queue.
    @Test("announcements handed back after a closed gap are spoken at the next one")
    func reinstatedAnnouncementsSurvive() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "done"), state: .thinking)

        let released = announcer.stateChanged(to: .listening)
        #expect(released == ["done"])
        #expect(announcer.pendingCount == 0)

        // The gap closed while the caller was awaiting the speech queue.
        announcer.reinstate(announcer.lastReleased)
        #expect(announcer.pendingCount == 1, "handed back, not lost")

        #expect(announcer.stateChanged(to: .listening) == ["done"])
    }

    @Test("a reinstated announcement stays ahead of one that arrived during the await")
    func reinstatedGoesToTheFront() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "older"), state: .thinking)
        _ = announcer.stateChanged(to: .listening)
        let originals = announcer.lastReleased

        // A second agent finished while the caller was awaiting.
        _ = announcer.submit(.init(full: "newer"), state: .hearing(""))
        announcer.reinstate(originals)

        let text = announcer.stateChanged(to: .listening).first ?? ""
        let older = text.range(of: "older")?.lowerBound
        let newer = text.range(of: "newer")?.lowerBound
        #expect(older != nil && newer != nil)
        #expect(older! < newer!, "the one that waited longest is still reported first")
    }

    @Test("reinstating nothing is not a state change")
    func reinstateEmptyIsANoOp() {
        var announcer = CompletionAnnouncer()
        announcer.reinstate([])
        #expect(announcer.pendingCount == 0)
    }
}

/// 's second leftover: *"Announcements do not stack into a monologue — three returns at once is a summary,
/// not three speeches."*
@Suite("Simultaneous returns collapse into one summary")
struct CompletionAnnouncerSummaryTests {

    private func announcement(_ text: String) -> CompletionAnnouncer.Announcement {
        CompletionAnnouncer.Announcement(full: text)
    }

    @Test("one return alone is spoken in full — there is nothing to summarise")
    func oneIsSpokenInFull() {
        var announcer = CompletionAnnouncer()
        let full = "The retry lives in Upload.swift. It backs off exponentially, capped at a minute."
        _ = announcer.submit(announcement(full), state: .thinking)
        #expect(announcer.stateChanged(to: .listening) == [full],
                "alone, the person gets the whole answer, not a headline")
    }

    @Test("three returns at one gap become a single sentence with the count and each headline")
    func threeCollapseIntoOneSummary() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(announcement("The retry lives in Upload.swift. It backs off exponentially."),
                             state: .hearing("and while you're at it"))
        _ = announcer.submit(announcement("There are four callers of ProcessRunner. Two are tests."),
                             state: .hearing(""))
        _ = announcer.submit(announcement("The build takes 41 seconds cold. Incremental is under four."),
                             state: .hearing(""))

        let spoken = announcer.stateChanged(to: .listening)
        #expect(spoken.count == 1, "one summary, not three speeches")
        let text = spoken.first ?? ""
        #expect(text.hasPrefix("Three came back."), "the count is a word, and it comes first")
        #expect(text.contains("The retry lives in Upload.swift."))
        #expect(text.contains("There are four callers of ProcessRunner."))
        #expect(text.contains("The build takes 41 seconds cold."))
        #expect(!text.contains("It backs off exponentially."),
                "the second sentence of each is on the board, not in the summary")
        #expect(text.hasSuffix("The details are on the board."))
    }

    @Test("two is a word, six is a digit — spoken counts stay short")
    func countIsAWordUpToFive() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(announcement("A."), state: .thinking)
        _ = announcer.submit(announcement("B."), state: .thinking)
        #expect((announcer.stateChanged(to: .listening).first ?? "").hasPrefix("Two came back."))

        for _ in 0..<6 { _ = announcer.submit(announcement("X."), state: .thinking) }
        #expect((announcer.stateChanged(to: .listening).first ?? "").hasPrefix("6 came back."))
    }

    @Test("six returns name five and count the rest")
    func sixNamesFiveAndCountsTheRest() {
        var announcer = CompletionAnnouncer()
        for name in ["Alpha.", "Bravo.", "Charlie.", "Delta.", "Echo.", "Foxtrot."] {
            _ = announcer.submit(announcement(name), state: .thinking)
        }
        let text = announcer.stateChanged(to: .listening).first ?? ""
        #expect(text.contains("Alpha."))
        #expect(text.contains("Echo."))
        #expect(!text.contains("Foxtrot."), "the sixth is counted, not read")
        #expect(text.lowercased().contains("and one more"))
    }

    @Test("a headline is the first sentence, cut at a word boundary, at most 80 characters")
    func headlineIsTheFirstSentenceCapped() {
        let short = CompletionAnnouncer.Announcement(
            full: "Nothing calls it. The symbol is dead and can go.")
        #expect(short.headline == "Nothing calls it.")

        // No sentence break at all: cut at a word boundary, no ellipsis — it is spoken, and "…" is either
        // silent or a stumble.
        let long = CompletionAnnouncer.Announcement(
            full: String(repeating: "word ", count: 40))
        #expect(long.headline.count <= CompletionAnnouncer.Announcement.maxHeadlineCharacters)
        #expect(!long.headline.hasSuffix(" "))

        // A version number is not a sentence end.
        let versioned = CompletionAnnouncer.Announcement(full: "It costs $0.89 per run. Cheap.")
        #expect(versioned.headline == "It costs $0.89 per run.")

        // A caller who has a better headline is believed.
        let supplied = CompletionAnnouncer.Announcement(
            full: "The lookup for the retry path failed: the agent timed out after ten minutes.",
            headline: "The retry lookup failed.")
        #expect(supplied.headline == "The retry lookup failed.")
    }

    // MARK: - Reinstating what a summary covered

    /// The summary is a string; it cannot be split.
    @Test("a summary's originals go back separately, not as one unsplittable string")
    func reinstatingASummaryRestoresTheOriginals() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(announcement("Alpha."), state: .thinking)
        _ = announcer.submit(announcement("Bravo."), state: .thinking)
        _ = announcer.submit(announcement("Charlie."), state: .thinking)

        let spoken = announcer.stateChanged(to: .listening)
        #expect(spoken.count == 1)
        let originals = announcer.lastReleased
        #expect(originals.count == 3, "the three behind the summary are recoverable")

        // The gap closed while the caller awaited the speech queue.
        announcer.reinstate(originals)
        #expect(announcer.pendingCount == 3, "three announcements, not one fused string")

        // A fourth arrives before the next gap: it summarises as four.
        _ = announcer.submit(announcement("Delta."), state: .hearing(""))
        let again = announcer.stateChanged(to: .listening).first ?? ""
        #expect(again.hasPrefix("Four came back."))
        #expect(again.contains("Alpha.") && again.contains("Delta."))
    }

    @Test("ending the conversation still discards a summary's worth, and leaves nothing to reinstate")
    func offDiscardsEvenWhenSeveralAreHeld() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(announcement("Alpha."), state: .thinking)
        _ = announcer.submit(announcement("Bravo."), state: .thinking)
        #expect(announcer.stateChanged(to: .off).isEmpty)
        #expect(announcer.pendingCount == 0)
        #expect(announcer.lastReleased.isEmpty, "nothing from a dead conversation is recoverable")
        #expect(announcer.stateChanged(to: .listening).isEmpty)
    }

    // MARK: - When there is no conversation at all

    /// The headless run finished 19 seconds after the log recorded `conversation — states stream ended`, so
    /// `announceCompletion`'s `guard conversation.status == .live` returned and the person heard nothing:
    /// "there was no notification".
    @Test("with no conversation live, a completion is spoken immediately — there is no gap to wait for")
    func notLiveSpeaksNow() {
        #expect(CompletionAnnouncer.route(state: .off, live: false) == .speakNow)
        // The state is meaningless when nothing is running; every value of it routes the same way, so a stale
        // one cannot silence an announcement.
        for state in [ConversationState.listening, .hearing(""), .thinking, .speaking, .confirming(ConfirmationPrompt(brief: "q"))] {
            #expect(CompletionAnnouncer.route(state: state, live: false) == .speakNow)
        }
    }

    @Test("in a live conversation the gap rule is unchanged")
    func liveKeepsTheGapRule() {
        #expect(CompletionAnnouncer.route(state: .listening, live: true) == .speakNow)
        #expect(CompletionAnnouncer.route(state: .hearing(""), live: true) == .hold)
        #expect(CompletionAnnouncer.route(state: .thinking, live: true) == .hold)
        #expect(CompletionAnnouncer.route(state: .speaking, live: true) == .hold)
        #expect(CompletionAnnouncer.route(state: .confirming(ConfirmationPrompt(brief: "push?")), live: true) == .hold)
    }

    /// `.off` while `live` is the conversation being torn down under the announcement.
    @Test("a conversation ending under an announcement still drops it")
    func liveButOffDrops() {
        #expect(CompletionAnnouncer.route(state: .off, live: true) == .drop)
    }
}

/// This is the third place the same answer has to land.
@Suite("Withdrawing an announcement that has been answered elsewhere")
struct CompletionAnnouncerWithdrawalTests {

    @Test("a held announcement withdrawn by id is never released")
    func withdrawnAnnouncementIsNotReleasedLater() {
        var announcer = CompletionAnnouncer()

        _ = announcer.submit(
            .init(full: "The agent on canvas-mac wants to write app.py — allow?", id: "req-1"),
            state: .hearing("still talking"))
        _ = announcer.submit(.init(full: "The lookup came back."), state: .hearing("still talking"))
        #expect(announcer.pendingCount == 2)

        // Allow, clicked on the board, while both are still held.
        announcer.withdraw(matching: "req-1")
        #expect(announcer.pendingCount == 1)

        #expect(announcer.stateChanged(to: .listening) == ["The lookup came back."],
                "an answered question was asked again at the next gap")
    }

    /// A withdrawal has to reach `lastReleased` too, or the caller's own `reinstate` — the gap closing under
    /// a release — puts the answered question straight back into the queue.
    @Test("a withdrawn announcement cannot come back through reinstate")
    func withdrawalSurvivesReinstate() {
        var announcer = CompletionAnnouncer()

        _ = announcer.submit(.init(full: "May I write app.py?", id: "req-1"), state: .listening)
        #expect(announcer.pendingCount == 0, "it was released, not held")

        announcer.withdraw(matching: "req-1")
        announcer.reinstate(announcer.lastReleased)

        #expect(announcer.pendingCount == 0)
        #expect(announcer.stateChanged(to: .listening).isEmpty)
    }

    @Test("withdrawing an id nothing carries changes nothing")
    func withdrawingAnUnknownIDIsANoOp() {
        var announcer = CompletionAnnouncer()
        _ = announcer.submit(.init(full: "The lookup came back."), state: .hearing("mid-word"))

        announcer.withdraw(matching: "req-9")

        #expect(announcer.pendingCount == 1)
        #expect(announcer.stateChanged(to: .listening) == ["The lookup came back."])
    }
}
