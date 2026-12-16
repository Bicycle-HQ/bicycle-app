import Foundation
import Testing
@testable import Base
@testable import Work

/// Which unrecorded fact writes a launch replays, and in what order.
///
/// The failure this file exists to prevent is subtle and was found only by
/// composing two separately-reasonable bounds. Replay ran newest-first;
/// abandonment takes oldest-first. Running in opposite directions means the
/// card nearest to being given up on is the LAST one retried. Add a fixed
/// global budget consumed as a prefix of sorted sessions, and the same
/// sessions win it every launch — so a later session's oldest cards could
/// reach abandonment having never been attempted once. Silent loss, in the
/// path whose entire job is to prevent silent loss.
struct ReplayPlanTests {

    static func card(
        sessionID: String, stoppedAt: Date, resolvedAt: Date? = nil, factsAbandonedAt: Date? = nil
    ) -> OutcomeCard {
        OutcomeCard(
            sessionID: sessionID,
            repoPath: "/tmp/does-not-matter-repo",
            sessionName: "a test session",
            briefExcerpt: "make a small change",
            window: TurnWindow(transcriptPath: "/tmp/t.jsonl", startOffset: 0, endOffset: 128,
                               rootUUID: "root-1", promptID: "prompt-1"),
            dispatchedAt: stoppedAt.addingTimeInterval(-20),
            stoppedAt: stoppedAt,
            resolvedAt: resolvedAt ?? stoppedAt,
            state: .ready(Digest(
                summary: "did the thing", changes: ["one file"], verification: "ran the suite",
                nextSteps: [], blockers: [], completionStatus: .completed,
                verificationStatus: .verifiedByEvidence, evidence: ["passed"], evidenceUnverified: []
            )),
            factsAbandonedAt: factsAbandonedAt
        )
    }

    /// Replay order must be the order the writes were originally ENQUEUED,
    /// which `resolvedAt` records — not `stoppedAt`. Extractions run
    /// concurrently, so a turn that stopped earlier can resolve later, and
    /// metadata ops are order-sensitive enough that rebuilding in the wrong
    /// order can produce a different document.
    @Test("replay follows the original enqueue order, not stop order")
    func replayFollowsEnqueueOrderNotStopOrder() {
        // Stop order and resolve order are deliberately INVERTED here: the
        // turn that stopped first took longest to extract, so it was
        // enqueued last. Ordering by stoppedAt gets this exactly backwards.
        let cards = ["s1": [
            Self.card(sessionID: "s1",
                      stoppedAt: Date(timeIntervalSince1970: 1_000_000),
                      resolvedAt: Date(timeIntervalSince1970: 1_000_900)),
            Self.card(sessionID: "s1",
                      stoppedAt: Date(timeIntervalSince1970: 1_000_100),
                      resolvedAt: Date(timeIntervalSince1970: 1_000_200))
        ]]

        let plan = OutcomeCoordinator.replayPlan(cards: cards, budget: 2)

        #expect(plan.scheduled.count == 2)
        #expect(
            plan.scheduled.first?.card.resolvedAt == Date(timeIntervalSince1970: 1_000_200),
            "the write enqueued FIRST must replay first, even though its turn stopped later"
        )
        #expect(plan.scheduled[1].card.resolvedAt == Date(timeIntervalSince1970: 1_000_900))
    }

    /// With more sessions than budget, ordering sessions by id meant the
    /// same lexicographic prefix won every launch and the suffix was never
    /// served at all. What actually decides who needs the budget is who can
    /// LOSE something: only a session near `CanvasStore`'s abandonment
    /// ceiling can, and that is a function of backlog size, not of name.
    @Test("with more sessions than budget, the sessions nearest the abandonment ceiling are served")
    func sessionsAreServedByBacklogNotByName() {
        var cards: [String: [OutcomeCard]] = [:]
        // 600 sessions, one pending card each: far below any ceiling.
        for index in 0..<600 {
            let sessionID = String(format: "aaa-%04d", index)
            cards[sessionID] = [Self.card(sessionID: sessionID, stoppedAt: Date(timeIntervalSince1970: 1_000_000))]
        }
        // One session in real danger, and named last alphabetically.
        let atRisk = "zzz-at-risk"
        cards[atRisk] = (0..<180).map {
            Self.card(sessionID: atRisk, stoppedAt: Date(timeIntervalSince1970: 1_000_000 + Double($0)))
        }

        let plan = OutcomeCoordinator.replayPlan(cards: cards, budget: 500)

        let servedAtRisk = plan.scheduled.filter { $0.sessionID == atRisk }.count
        #expect(
            servedAtRisk > 0,
            "the only session that can abandon work got none of the budget -- sorted by name it is last of 601"
        )
        #expect(plan.scheduled.count == 500, "the budget must still be fully spent")
    }

    /// With more pending work than budget, every session must still advance.
    /// Consumed as a prefix, "aaa" and "bbb" would take all 500 every launch
    /// and "zzz" would never be reached — while its own retention ceiling
    /// kept abandoning its oldest cards, unattempted.
    @Test("no session is starved when pending work exceeds the launch budget")
    func budgetIsSharedAcrossSessionsRatherThanConsumedAsAPrefix() {
        let sessionIDs = ["aaa", "bbb", "mmm", "yyy", "zzz"]
        var cards: [String: [OutcomeCard]] = [:]
        for sessionID in sessionIDs {
            cards[sessionID] = (0..<200).map {
                Self.card(sessionID: sessionID, stoppedAt: Date(timeIntervalSince1970: 1_000_000 + Double($0)))
            }
        }

        let budget = 500
        let plan = OutcomeCoordinator.replayPlan(cards: cards, budget: budget)

        #expect(plan.scheduled.count == budget, "the budget must be spent, not left on the table")
        #expect(plan.deferred == 1_000 - budget)
        for sessionID in sessionIDs {
            let share = plan.scheduled.filter { $0.sessionID == sessionID }.count
            #expect(
                share > 0,
                "session \(sessionID) got no replay at all -- its oldest cards can be abandoned unattempted"
            )
            #expect(share == budget / sessionIDs.count, "an equal share, since every session has work pending")
        }
    }

    /// A card already given up on must not be scheduled: re-scheduling it is
    /// the endless retry the abandonment marker exists to end.
    @Test("an abandoned card is never scheduled again")
    func abandonedCardsAreNotRescheduled() {
        let cards = ["s1": [
            Self.card(sessionID: "s1", stoppedAt: Date(timeIntervalSince1970: 1_000_000),
                 factsAbandonedAt: Date(timeIntervalSince1970: 1_500_000)),
            Self.card(sessionID: "s1", stoppedAt: Date(timeIntervalSince1970: 1_000_001))
        ]]

        let plan = OutcomeCoordinator.replayPlan(cards: cards, budget: 10)

        #expect(plan.scheduled.count == 1, "only the card that has not been given up on")
        #expect(plan.scheduled.first?.card.stoppedAt == Date(timeIntervalSince1970: 1_000_001))
        #expect(plan.deferred == 0, "an abandoned card is not deferred work either -- it is finished")
    }
}
