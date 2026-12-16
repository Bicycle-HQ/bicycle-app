import Foundation
import Testing
@testable import Base
@testable import VoiceTurn

// VOI-28, the generative-UI ticket — T11.
//
// The document these tests read is the shape `AuthoringRunner.houseRules`
// actually asks the model for, prop orders taken from CONTRACT.md §2:
// `SectionItem(id, title, [bodyId])` with the body as a child `TextContent`,
// a `Button("Why?", Action([@ToAssistant("why:<id>")]), "secondary")` after
// each section, and `FollowUpItem(question)` — one argument, no action.
private let authoredDocument = """
root = Card([header, sections, s2Why, followups])
header = CardHeader("Cold start", "Why the first turn is slow")
sections = SectionBlock([s1, s2])
s1 = SectionItem("s1", "What happens", [s1body])
s1body = TextContent("The model is loaded from disk on the first turn.")
s2 = SectionItem("s2", "Forking the parent", [s2body])
s2body = TextContent("Each look-up forks the parent session so the transcript is shared.")
s2WhyButton = Button("Why?", Action([@ToAssistant("why:s2")]), "secondary")
s2Why = Buttons([s2WhyButton])
followups = FollowUpBlock([f1])
f1 = FollowUpItem("Why start cold?")
"""

/// The shape the rules ask for since 2026-09-07: no SectionBlock, a block
/// chosen for the data (a `Table` here), and a why button whose LABEL is the
/// question — the `why:<id>` message is only the wire that carries the block
/// back.
private let freeFormDocument = """
root = Card([header, lede, tickets, whys, followups])
header = CardHeader("Three tickets", "VOI-80, VOI-82 and VOI-91 are open")
lede = TextCallout("info", "Three are open", "VOI-80 and VOI-91 are unstarted; VOI-82 is in review.")
tickets = Table([ticketID, ticketState])
ticketID = Col("id", ["VOI-80", "VOI-82", "VOI-91"])
ticketState = Col("state", ["Todo", "In Review", "Todo"])
ticketsWhy = Button("Why is VOI-82 still in review?", Action([@ToAssistant("why:tickets")]), "secondary")
whys = Buttons([ticketsWhy])
followups = FollowUpBlock([f1])
f1 = FollowUpItem("What blocks VOI-91?")
"""

private func action(_ type: String, _ message: String) -> IslandAction {
    IslandAction(actionType: type, paramsJSON: "{}", message: message)
}

@Suite("FollowUpRouter")
struct FollowUpRouterTests {

    /// The `Button` path: the only one that can carry a prefix at all.
    @Test("a why: click becomes a question naming the section's title, anchored on its block")
    func whyClickNamesTheSection() {
        let decision = FollowUpRouter.decide(
            action: action("continue_conversation", "why:s2"), parentDocument: authoredDocument
        )
        #expect(decision?.question == "Why Forking the parent?")
        #expect(decision?.anchorBlock == "s2")
        #expect(decision?.signal == .askedAbout(location: "block:s2"))
    }

    /// The document's own spelling of the same action, per CONTRACT.md §4 —
    /// `@ToAssistant` in the source, `continue_conversation` on the wire.
    @Test("the ToAssistant spelling of the action type is recognised too")
    func toAssistantSpelling() {
        let decision = FollowUpRouter.decide(
            action: action("ToAssistant", "why:s1"), parentDocument: authoredDocument
        )
        #expect(decision?.question == "Why What happens?")
        #expect(decision?.anchorBlock == "s1")
    }

    /// THE CORRECTION. `FollowUpItem` has no `Action` argument (CONTRACT.md
    /// §2), so a chip's click arrives as the bare question — the brief's
    /// `ask:<question>` prefix is unproducible and is not looked for.
    @Test("a follow-up chip arrives as the bare question and is a chose signal")
    func followUpChipIsTheBareQuestion() {
        let decision = FollowUpRouter.decide(
            action: action("continue_conversation", "Why start cold?"), parentDocument: authoredDocument
        )
        #expect(decision?.question == "Why start cold?")
        #expect(decision?.anchorBlock == nil)
        #expect(decision?.signal == .chose(option: "Why start cold?", because: nil))
    }

    @Test("an action type this router does not own is dropped")
    func foreignActionTypeIsDropped() {
        #expect(FollowUpRouter.decide(action: action("open_url", "https://example.com"),
                                      parentDocument: authoredDocument) == nil)
    }

    @Test("a continuation with an empty message, and a bare why: with no id, are both dropped")
    func malformedMessagesAreDropped() {
        #expect(FollowUpRouter.decide(action: action("continue_conversation", "   "),
                                      parentDocument: authoredDocument) == nil)
        #expect(FollowUpRouter.decide(action: action("continue_conversation", "why:"),
                                      parentDocument: authoredDocument) == nil)
    }

    /// A click on a document this build could not read is still a click.
    @Test("a why: click on an unknown id falls back to the id itself")
    func unknownSectionFallsBackToTheID() {
        let decision = FollowUpRouter.decide(
            action: action("continue_conversation", "why:s9"), parentDocument: authoredDocument
        )
        #expect(decision?.question == "Why s9?")
        #expect(decision?.anchorBlock == "s9")
    }

    @Test("blockText carries the section's statement and the child that holds its body")
    func blockTextCarriesTheBody() {
        let text = FollowUpRouter.blockText(for: "s2", in: authoredDocument)
        #expect(text?.contains("s2 = SectionItem(\"s2\", \"Forking the parent\", [s2body])") == true)
        #expect(text?.contains("Each look-up forks the parent session") == true)
        #expect(FollowUpRouter.blockText(for: "nope", in: authoredDocument) == nil)
    }

    /// The two-argument shape the brief assumed, kept readable so a document
    /// written to the older rule is not silently unreadable.
    @Test("a two-argument SectionItem still yields its title")
    func twoArgumentSectionItem() {
        let document = "s2 = SectionItem(\"Forking the parent\", [b])"
        #expect(FollowUpRouter.sectionTitle(for: "s2", in: document) == "Forking the parent")
    }

    /// VOI-28, 2026-09-07. The rules now put the CLAIM in the why button's
    /// label, because a bare "Why?" is not a question anyone asked and a
    /// `Table` has no section title to fall back on. The label is the
    /// question; `why:<id>` is only how the block travels.
    @Test("a labelled why button's own label is the question that gets asked")
    func labelledWhyButtonIsTheQuestion() {
        let decision = FollowUpRouter.decide(
            action: action("continue_conversation", "why:tickets"), parentDocument: freeFormDocument
        )
        #expect(decision?.question == "Why is VOI-82 still in review?")
        #expect(decision?.anchorBlock == "tickets")
        #expect(decision?.signal == .askedAbout(location: "block:tickets"))
    }

    /// A block with no title of its own and no label to read: the id, so a
    /// real click is never dropped — but nothing is invented for it either.
    @Test("blockText carries a Table's own statement and the columns it names")
    func blockTextCarriesATable() {
        let text = FollowUpRouter.blockText(for: "tickets", in: freeFormDocument)
        #expect(text?.contains("tickets = Table([ticketID, ticketState])") == true)
        #expect(text?.contains("Col(\"state\", [\"Todo\", \"In Review\", \"Todo\"])") == true)
    }

    /// The old rules' bare `Button("Why?", ...)`. Its label says nothing, so
    /// the section's own title is still what names the question — documents
    /// authored before 2026-09-07 are still on boards.
    @Test("a bare Why? label is ignored in favour of the section title")
    func bareWhyLabelFallsBackToTheSectionTitle() {
        let decision = FollowUpRouter.decide(
            action: action("continue_conversation", "why:s2"), parentDocument: authoredDocument
        )
        #expect(decision?.question == "Why Forking the parent?")
    }

    @Test("an escaped quote inside a title survives the read")
    func escapedQuotesSurvive() {
        let document = "s1 = SectionItem(\"s1\", \"The \\\"cold\\\" start\", [b])"
        #expect(FollowUpRouter.sectionTitle(for: "s1", in: document) == "The \"cold\" start")
    }
}
