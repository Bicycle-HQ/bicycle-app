import Foundation
import Testing
@testable import Base
@testable import Compose

/// Fix D: the card the person watches while work is happening now says where
/// the work went.
///
/// The harness never appeared on a working island at all, and the model and
/// the effort only ever showed after the run finished, in `foldTitle`. So the
/// one surface someone looks at while deciding whether to reroute was the one
/// that would not tell them what there was to reroute FROM.
///
/// The owner's rule is no tests for UI polish beyond what the existing suite
/// already pins, so these stay on the pure title derivation — no coordinator,
/// no document, no layout — plus the one assertion `WorkingIslandDriverTests`
/// already makes about the word "jev", which must stay true of the new title.
@Suite("The working island's route line")
struct WorkingIslandRouteTitleTests {

    private func run(brief: String = "find my portfolio allocation",
                     verb: LookupVerb = .claude,
                     model: String? = ModelCatalog.ID.claudeSonnet5,
                     effort: ReasoningEffort = .medium) -> WorkRun {
        WorkRun(
            id: UUID(), brief: brief, cwd: "/repo", parentSessionID: nil, verb: verb,
            scope: .board(id: UUID(), sessionID: "sess-1"), startedAt: Date(),
            state: .running, finishedAt: nil, model: model, reasoningEffort: effort)
    }

    @Test("the title leads with harness, model and reasoning, then the brief")
    func titleNamesTheWholeRoute() {
        #expect(WorkingIslandDriver.title(for: run())
                == "Claude · sonnet · medium — find my portfolio allocation")
    }

    @Test("a Codex run says Codex")
    func codexIsNamed() {
        let title = WorkingIslandDriver.title(for: run(verb: .codex, model: ModelCatalog.ID.gpt56Terra))
        #expect(title.hasPrefix("Codex · terra · medium — "))
    }

    /// Nothing to claim, nothing said: a run with no resolved model and the
    /// model's own default reasoning names the harness and stops there,
    /// rather than printing "inherit" or "model default" at the person.
    @Test("unresolved parts of the route are left out rather than guessed at")
    func unknownPartsAreOmitted() {
        let title = WorkingIslandDriver.title(for: run(model: nil, effort: .modelDefault))
        #expect(title == "Claude — find my portfolio allocation")
    }

    /// The router is Canvas's business, not the person's — the same rule
    /// `foldTitle` is already pinned by.
    @Test("the route line never says jev")
    func theRouteLineNeverSaysJev() {
        #expect(!WorkingIslandDriver.title(for: run()).localizedCaseInsensitiveContains("jev"))
    }

    /// A restored card (`restore(boardID:)`) has the harness its ledger row
    /// kept and has never had a model or an effort. It names what it knows.
    @Test("a restored card names the harness it has and invents no model")
    func aRestoredCardNamesWhatItHas() {
        let title = WorkingIslandDriver.title(
            harness: .codex, model: nil, effort: .modelDefault, name: "check the order book")
        #expect(title == "Codex — check the order book")
    }

    /// A caller with no route at all — nothing in the app has one today, and
    /// the old shape is what a test written before this change asserts.
    @Test("with no harness at all the title is the one it always was")
    func noRouteKeepsTheOldTitle() {
        #expect(WorkingIslandDriver.title(harness: nil, model: "x", effort: .high, name: "a brief")
                == "Working: a brief")
    }

    @Test("a long brief is still cut to its first 48 characters")
    func theBriefIsStillClipped() {
        let long = String(repeating: "a", count: 80)
        let title = WorkingIslandDriver.title(for: run(brief: long))
        #expect(title.hasSuffix(" — " + String(repeating: "a", count: 48)))
    }
}
