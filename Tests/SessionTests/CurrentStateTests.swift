import Foundation
import Testing
@testable import KnowledgeBase

/// The block that tells the voice model what this repository is right now.
///
/// The problem it exists for, measured 2026-09-09: the fact store for this
/// checkout was 9 KB, last written on 21 August, and named no PR, branch,
/// handover or ticket after VOI-40. So "pier 22" had nothing to resolve
/// against and "merge the bn" had no branch to be a mishearing of. This is
/// context, not acoustic boosting — the model is not being told to hear
/// better, it is being told what exists.
struct CurrentStateTests {

    // MARK: - The ticket ids in the recent subjects

    /// The pattern is `[A-Z]{2,5}-\d+`, deduplicated, in the order the
    /// commits are read — newest first, because that is the order the
    /// subjects arrive in and the order that matters when resolving a name.
    @Test("ticket ids are extracted from commit subjects, deduplicated, in order")
    func extractsTicketIDs() {
        let subjects = [
            "Merge voi-76-explanation-document into integration-voi53-77 (VOI-76)",
            "feat(authoring): a change is explained in teaching order (VOI-76)",
            "fix(voice): a reply that promises an action carries the tool call (VOI-106)",
            "docs: the 9 September scoping — what M5 has left",
            "feat(boards): deleting a board forgets its activity too (VOI-103, VOI-104)",
        ]
        #expect(CurrentState.tickets(in: subjects) == ["VOI-76", "VOI-106", "VOI-103", "VOI-104"])
    }

    /// The shapes that are NOT a ticket id. A branch name is lowercase, a
    /// year is not a project key, and a single letter is not one either.
    @Test("lowercase branch names, dates and one-letter keys are not ticket ids")
    func rejectsThingsThatLookLikeTicketIDs() {
        let subjects = [
            "Merge voi-53-channel-before-format into integration-voi53-77",
            "docs: handover 2026-09-08 evening",
            "fix: the A-1 case",
            "feat: LONGKEY-9 is too long a key",
        ]
        #expect(CurrentState.tickets(in: subjects).isEmpty)
    }

    // MARK: - Where the code is, out of the last handover

    /// A real handover's shape: an `## N. WHERE THE CODE IS` heading, a
    /// markdown table, some prose, then the next heading. Everything from
    /// the heading to the next one, and nothing after it.
    private static let handover = """
        # Handover — 2026-09-08 evening

        ## 0. THE HEADLINE

        Nine tickets landed.

        ## 1. WHERE THE CODE IS

        | Branch / PR | State |
        | -- | -- |
        | `develop` | **`e8fc037`**, pushed. |
        | PR #21 `integration-voi103-104` | **OPEN, verified.** |

        `Canvas.app` was built 22:43 from `bd26db6`.

        ---

        ## 2. WHAT LANDED

        Nine tickets. Each was built by a subagent.
        """

    @Test("the section under a Where the code is heading is taken, and nothing after the next heading")
    func extractsWhereTheCodeIs() throws {
        let section = try #require(CurrentState.whereTheCodeIs(inHandover: Self.handover))
        #expect(section.contains("| Branch / PR | State |"))
        #expect(section.contains("| PR #21 `integration-voi103-104` | **OPEN, verified.** |"))
        #expect(section.contains("`Canvas.app` was built 22:43 from `bd26db6`."))
        #expect(!section.contains("WHAT LANDED"), "the next heading ends the section")
        #expect(!section.contains("Nine tickets. Each was built by a subagent."))
        #expect(!section.hasPrefix("\n"), "leading blank lines are dropped")
    }

    /// The real directory holds `session-handover-phase-c.md` beside the
    /// dated ones, and it sorts after every date there will ever be. Taking
    /// a plain maximum picked it, and it has no "where the code is" section
    /// at all — so the block shipped with no table for a reason that was
    /// entirely a filename.
    @Test("the newest handover is the greatest DATED name, never an undated one")
    func picksTheNewestDatedHandover() {
        let names = ["session-handover-2026-09-07.md", "session-handover-2026-09-08.md",
                     "session-handover-2026-09-08b.md", "session-handover-phase-c.md",
                     "DESIGN.md", "session-handover-2026-09-04b.md"]
        #expect(CurrentState.newestHandover(among: names) == "session-handover-2026-09-08b.md")
        // With nothing dated, an undated handover is better than none.
        #expect(CurrentState.newestHandover(among: ["session-handover-phase-c.md", "README.md"])
                == "session-handover-phase-c.md")
        #expect(CurrentState.newestHandover(among: ["README.md"]) == nil)
    }

    @Test("a handover with no such heading yields nothing rather than the whole file")
    func noSectionMeansNothing() {
        #expect(CurrentState.whereTheCodeIs(inHandover: "# Handover\n\n## 1. WHAT LANDED\n\nStuff.") == nil)
    }

    @Test("the section is capped at forty lines")
    func capsTheSectionAtFortyLines() throws {
        let long = "## 1. Where the code is\n\n"
            + (1...200).map { "| row \($0) | state |" }.joined(separator: "\n")
        let section = try #require(CurrentState.whereTheCodeIs(inHandover: long))
        #expect(section.components(separatedBy: "\n").count == 40)
    }

    // MARK: - The render

    private static let state = CurrentState(
        branch: "integration-voi53-77",
        tickets: ["VOI-76", "VOI-106", "VOI-53"],
        pullRequests: [
            .init(number: 22, title: "VOI-53, VOI-77, VOI-106, VOI-76: comprehension gate and the rest",
                  headRefName: "integration-voi53-77"),
            .init(number: 15, title: "VOI-95: bring your own endpoint",
                  headRefName: "voi-95-bring-your-own-endpoint"),
        ],
        whereTheCodeIs: "| Branch / PR | State |\n| `develop` | pushed |"
    )

    /// The first line says what the block is FOR. Without it a model reads a
    /// branch name and a list of numbers and has no reason to reach for them
    /// when a word arrives half-heard.
    @Test("the block opens by saying what it is for, with the misheard-name example")
    func rendersThePreface() {
        let block = Self.state.render()
        #expect(block.hasPrefix("Current state of the repository, for resolving what the person names"))
        #expect(block.contains(#"a misheard "pier 22" is PR #22 when that is the only open pull request"#))
    }

    @Test("the render names the branch, the recent tickets and every open PR with its head branch")
    func rendersTheSources() {
        let block = Self.state.render()
        #expect(block.contains("Branch: integration-voi53-77"))
        #expect(block.contains("VOI-76, VOI-106, VOI-53"))
        #expect(block.contains("PR #22 (integration-voi53-77) — VOI-53, VOI-77, VOI-106, VOI-76: comprehension gate and the rest"))
        #expect(block.contains("PR #15 (voi-95-bring-your-own-endpoint) — VOI-95: bring your own endpoint"))
        #expect(block.contains("| Branch / PR | State |"))
    }

    /// A section with nothing in it is left out, not printed empty: a
    /// repository with no open PRs must not read as one whose PRs failed to
    /// load, and `gh` being absent is exactly that case.
    @Test("empty sections are omitted, and a branch alone still renders")
    func omitsEmptySections() {
        let bare = CurrentState(branch: "main").render()
        #expect(bare.contains("Branch: main"))
        #expect(!bare.contains("Open pull requests"))
        #expect(!bare.contains("Recent tickets"))
        #expect(!bare.contains("Where the code is"))
    }

    @Test("a successful empty PR query differs from an unavailable GitHub query")
    func distinguishesUnavailablePullRequests() {
        let empty = CurrentState(branch: "main", pullRequests: [], pullRequestsAvailable: true).render()
        let unavailable = CurrentState(branch: "main", pullRequests: [], pullRequestsAvailable: false).render()
        #expect(!empty.contains("Open pull requests"))
        #expect(unavailable.contains("Open pull requests: unavailable"))
        #expect(unavailable.contains("authentication"))
    }

    /// The block rides in the cached prefix of every turn of a conversation,
    /// so its size is paid on every request. Two kilobytes buys the branch,
    /// the tickets, the PRs and a table; a whole handover would buy nothing
    /// more and cost it forever.
    @Test("the render is capped at two kilobytes, and drops the handover before the PRs")
    func capsTheRender() {
        let huge = CurrentState(
            branch: "integration-voi53-77",
            tickets: (1...80).map { "VOI-\($0)" },
            pullRequests: (1...30).map {
                .init(number: $0, title: String(repeating: "a long pull request title ", count: 4),
                      headRefName: "branch-\($0)")
            },
            whereTheCodeIs: (1...40).map { "| a long table row number \($0) | with a long state beside it |" }
                .joined(separator: "\n")
        )
        let block = huge.render()
        #expect(block.count <= CurrentState.maximumRenderedCharacters)
        #expect(block.contains("Branch: integration-voi53-77"), "the branch survives everything")
        #expect(!block.contains("a long table row number 40"), "the handover is the first thing to go")
    }

    // MARK: - The read, and its ceiling

    private struct SlowReader: CurrentStateReading {
        func read() async -> CurrentState? {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return CurrentState(branch: "never-arrives")
        }
    }

    private struct EmptyReader: CurrentStateReading {
        func read() async -> CurrentState? { nil }
    }

    /// Two seconds is the whole budget, and the failure is a missing block
    /// rather than a slow conversation: this runs once at build time, and a
    /// `gh` call against a network that is not there must not be the reason
    /// the first spoken reply is late.
    @Test("a reader that does not answer inside the timeout yields no block, and says so in the trace")
    func timesOut() async {
        let traced = TraceBox()
        let state = await CurrentState.read(using: SlowReader(), timeoutSeconds: 0.05,
                                            trace: { traced.note($0) })
        #expect(state == nil)
        #expect(traced.lines.contains { $0.contains("current state") && $0.contains("timed out") })
    }

    @Test("a reader with nothing to say yields no block and no trace of failure")
    func emptyReaderIsNotAFailure() async {
        let traced = TraceBox()
        let state = await CurrentState.read(using: EmptyReader(), trace: { traced.note($0) })
        #expect(state == nil)
        #expect(traced.lines.isEmpty, "nothing to report is not a failure to report")
    }

    private final class TraceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func note(_ line: String) { lock.lock(); stored.append(line); lock.unlock() }
        var lines: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }
}
