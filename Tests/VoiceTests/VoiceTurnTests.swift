import Foundation
import Testing
@testable import Base
@testable import Decide
@testable import Compose
@testable import TestSupport

// The hands-free frame pipeline is the only turn path, and its tests live beside its processors.

// MARK: -: a spoken turn with a block selected

/// The other half of a turn, and the one nobody presses a key for: the person has highlighted a paragraph in
/// an explanation island and then simply SPOKEN.
@Suite("Anchored turns (VOI-54)")
struct AnchoredTurnTests {

    private static let document = """
    root = Card([header, sections])
    header = CardHeader("Cold start", "Why the first turn is slow")
    sections = SectionBlock([s2])
    s2 = SectionItem("s2", "Forking the parent", [s2body])
    s2body = TextContent("Each look-up forks the parent session.")
    """

    /// The frame swap itself: with something highlighted, the final transcript leaves the ASR as an anchored
    /// USER TURN rather than as a bare transcription, carrying the island, the block and the text the page
    /// said was selected.
    @Test("a transcript spoken with a block selected becomes an anchored user turn")
    func aSpokenTurnCarriesTheSelection() async {
        let processor = AnchoredTurnProcessor(selection: {
            AnchoredTurnProcessor.Selection(islandID: "answer-1", blockID: "s2",
                                            text: "Each look-up forks the parent session.")
        })
        let sp = await ScriptedPipeline.make([processor, PassThroughProcessor()],
                                             names: ["anchor", "tail"])

        await sp.push(TranscriptionFrame(text: "why does that happen?"))

        let tail = await sp.frames(at: 1)
        #expect(tail.compactMap { $0 as? TranscriptionFrame }.isEmpty,
                "the bare transcript must not also travel — that would be two turns for one question")
        guard let turn = tail.compactMap({ $0 as? UserTurnFrame }).first else {
            Issue.record("expected a UserTurnFrame; got \(tail.map { "\(type(of: $0))" })")
            return
        }
        #expect(turn.text == "why does that happen?")
        #expect(turn.originIslandID == "answer-1")
        #expect(turn.originBlockID == "s2")
        #expect(turn.context == "Each look-up forks the parent session.")
        #expect(turn.source == .speech, "a spoken turn is not a click, and the gate reads the two differently")
    }

    /// Nothing selected is the ordinary case and must cost it nothing: the transcript travels exactly as it
    /// always has.
    @Test("with nothing selected the transcript is untouched")
    func anUnanchoredTranscriptIsUntouched() async {
        let processor = AnchoredTurnProcessor(selection: { nil })
        let sp = await ScriptedPipeline.make([processor, PassThroughProcessor()],
                                             names: ["anchor", "tail"])

        await sp.push(TranscriptionFrame(text: "what changed today?"))

        let tail = await sp.frames(at: 1)
        #expect(tail.compactMap { $0 as? TranscriptionFrame }.map(\.text) == ["what changed today?"])
        #expect(tail.compactMap { $0 as? UserTurnFrame }.isEmpty)
    }

    /// A highlight the page could not place in a named block anchors nothing: there is no position an answer
    /// about it could be written at, and `UserContextAggregator` reads a context with no block as a CLICK on
    /// an island — which a highlight is not.
    @Test("a selection with no block leaves the transcript alone")
    func aBlocklessSelectionIsNotAnAnchor() async {
        let processor = AnchoredTurnProcessor(selection: {
            AnchoredTurnProcessor.Selection(islandID: "answer-1", blockID: nil,
                                            text: "a sentence the page could not place")
        })
        let sp = await ScriptedPipeline.make([processor, PassThroughProcessor()],
                                             names: ["anchor", "tail"])

        await sp.push(TranscriptionFrame(text: "why does that happen?"))

        let tail = await sp.frames(at: 1)
        #expect(tail.compactMap { $0 as? TranscriptionFrame }.map(\.text) == ["why does that happen?"])
        #expect(tail.compactMap { $0 as? UserTurnFrame }.isEmpty)
    }

    /// An empty transcript is the ASR hearing nothing, and it means something downstream — `ConfirmationGate`
    /// reads it as an unheard reply.
    @Test("a whitespace-only transcript is never turned into a turn")
    func anEmptyTranscriptIsLeftAlone() async {
        let processor = AnchoredTurnProcessor(selection: {
            AnchoredTurnProcessor.Selection(islandID: "answer-1", blockID: "s2", text: "b")
        })
        let sp = await ScriptedPipeline.make([processor, PassThroughProcessor()],
                                             names: ["anchor", "tail"])

        await sp.push(TranscriptionFrame(text: "   "))

        let tail = await sp.frames(at: 1)
        #expect(tail.compactMap { $0 as? UserTurnFrame }.isEmpty)
        #expect(tail.compactMap { $0 as? TranscriptionFrame }.count == 1)
    }

    /// And what the model actually reads.
    @Test("an anchored turn's message names the part of the document, and carries only that part")
    func theAnchoredMessageCarriesOnlyTheBlock() {
        let blockText = """
        s2 = SectionItem("s2", "Forking the parent", [s2body])
        s2body = TextContent("Each look-up forks the parent session.")
        """
        let message = UserContextAggregator.userMessage(
            text: "why does that happen?", context: blockText, originBlockID: "s2"
        )

        #expect(message.hasPrefix("why does that happen?"))
        #expect(message.contains(UserContextAggregator.anchoredPreface))
        #expect(message.contains("Each look-up forks the parent session."))
        #expect(!message.contains("Cold start"),
                "the whole document is not folded in for an anchored turn")
        #expect(!message.contains("the island the person clicked on"),
                "a highlight is not a click, and the model must not be told it was")
    }

    /// The unanchored shapes are untouched: a click still says it was a click, and speech with nothing
    /// selected is still the words alone.
    @Test("an unanchored turn's message is unchanged")
    func unanchoredMessagesAreUnchanged() {
        #expect(UserContextAggregator.userMessage(text: "what changed today?", context: nil)
                    == "what changed today?")

        let clicked = UserContextAggregator.userMessage(
            text: "Why Forking the parent?", context: Self.document
        )
        #expect(clicked.contains("the island the person clicked on"))
        #expect(clicked.contains("Cold start"))
    }

    /// And the ORDER the turn leaves the aggregator in, which is what decides whether the anchor survives the trip.
    @Test("a user turn reaches the next node before the request it produced")
    func theTurnIsForwardedBeforeItsRequest() async {
        let sp = await ScriptedPipeline.make(
            [UserContextAggregator(store: ConversationHistoryStore()), PassThroughProcessor()],
            names: ["userContext", "tail"]
        )

        await sp.push(UserTurnFrame(text: "why does that happen?", context: "the block",
                                    originIslandID: "answer-1", originBlockID: "s2", source: .speech))
        await sp.settle()

        let tail = await sp.frames(at: 1)
        let shape = tail.map { "\(type(of: $0))" }
        guard let turn = tail.firstIndex(where: { $0 is UserTurnFrame }),
              let request = tail.firstIndex(where: { $0 is LLMRequestFrame }) else {
            Issue.record("expected both frames downstream; got \(shape)")
            return
        }
        #expect(turn < request, "got \(shape)")
    }
}
