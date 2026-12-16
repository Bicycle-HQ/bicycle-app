import Foundation
import Testing
@testable import Work

@Suite("Spoken background-task targeting")
struct BackgroundTaskTargetResolverTests {
    private let portfolio = BackgroundTaskTargetResolver.Task(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        brief: "Find my portfolio allocation and rebalance options",
        harness: .claude,
        model: "claude-sonnet-5",
        reasoning: .medium
    )
    private let release = BackgroundTaskTargetResolver.Task(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
        brief: "Review the release deployment checklist",
        harness: .codex,
        model: "gpt-5.6-terra",
        reasoning: .high
    )

    @Test("a harness names the one active task on that harness")
    func resolvesHarness() {
        #expect(BackgroundTaskTargetResolver.resolve("the Claude task", among: [portfolio, release]) == .one(portfolio))
    }

    @Test("a semantic description must match every significant word")
    func resolvesSemanticDescription() {
        #expect(BackgroundTaskTargetResolver.resolve("finding portfolio allocation", among: [portfolio, release]) == .one(portfolio))
        #expect(BackgroundTaskTargetResolver.resolve("portfolio deployment", among: [portfolio, release]) == .none)
    }

    /// A pronoun names no task.
    @Test("a generic stop request remains ambiguous")
    func genericRequestIsAmbiguous() {
        #expect(BackgroundTaskTargetResolver.resolve("cancel it", among: [portfolio, release]) == .ambiguous([portfolio, release]))
        #expect(BackgroundTaskTargetResolver.resolve("stop that", among: [portfolio, release]) == .ambiguous([portfolio, release]))
    }

    /// The spoken word rarely matches the brief's exact inflection: "finding portfolio allocation" is the
    /// task whose brief begins "Find my portfolio allocation".
    @Test("a described task matches the brief's own word forms")
    func describedTaskMatchesWordForms() {
        #expect(BackgroundTaskTargetResolver.resolve("finding portfolio allocation", among: [portfolio, release]) == .one(portfolio))
        #expect(BackgroundTaskTargetResolver.resolve("the deployments one", among: [portfolio, release]) == .one(release))
    }

    @Test("ordinal clarification follows the displayed, newest-first order")
    func ordinalUsesCandidateOrder() {
        #expect(BackgroundTaskTargetResolver.resolve("the second one", among: [portfolio, release]) == .one(release))
    }

    /// "one" was read as ordinal 0 before any term matching ran, so every "the <something> one" stopped the
    /// newest task whatever the something was.
    @Test("a harness word beside \"one\" describes the task, it is not an ordinal")
    func harnessWordBesideOneIsNotAnOrdinal() {
        #expect(BackgroundTaskTargetResolver.resolve("the codex one", among: [portfolio, release]) == .one(release))
        #expect(BackgroundTaskTargetResolver.resolve("cancel the codex one", among: [portfolio, release]) == .one(release))
        #expect(BackgroundTaskTargetResolver.resolve("the claude one", among: [portfolio, release]) == .one(portfolio))
    }

    @Test("a descriptive word beside \"one\" still has to match the task")
    func descriptiveWordBesideOneMustMatch() {
        #expect(BackgroundTaskTargetResolver.resolve("the portfolio one", among: [portfolio, release]) == .one(portfolio))
        #expect(BackgroundTaskTargetResolver.resolve("the deployment one", among: [portfolio, release]) == .one(release))
    }

    @Test("the harness words work with \"task\" as well as \"one\"")
    func harnessWordsWorkWithTask() {
        #expect(BackgroundTaskTargetResolver.resolve("the codex task", among: [portfolio, release]) == .one(release))
        #expect(BackgroundTaskTargetResolver.resolve("stop the claude task", among: [portfolio, release]) == .one(portfolio))
    }

    /// "one" with nothing else left after the filler words is still the ordinal it always was — that is what
    /// "one" means in reply to an ambiguity prompt.
    @Test("\"one\" on its own remains the first candidate")
    func bareOneRemainsAnOrdinal() {
        #expect(BackgroundTaskTargetResolver.resolve("one", among: [portfolio, release]) == .one(portfolio))
        #expect(BackgroundTaskTargetResolver.resolve("stop the first one", among: [portfolio, release]) == .one(portfolio))
    }
}
