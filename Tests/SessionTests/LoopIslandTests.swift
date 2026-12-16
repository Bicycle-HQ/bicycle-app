import Foundation
import Testing
@testable import Base
@testable import Stage

// VOI-135: a loop island does not speak when it lands.
//
// The ruling of 2026-09-13 is that a `Loop` island holds its spoken line
// until the reader presses the loop's speaker button — the sentence belongs
// to the figure being played, and a card that says it on arrival has spoken
// about a loop nobody has watched yet. Plain islands still speak on landing.
//
// `AppModel` is the only thing that can make that decision at runtime and it
// has no unit tests, so the decision itself is this pure function and the app
// asks it.
@Suite("LoopIsland")
struct LoopIslandTests {

    @Test("a document whose statement draws a Loop contains one")
    func findsALoop() {
        #expect(LoopIsland.containsLoop("""
        root = Card([lp])
        fl = Flow([n1], [], "The mill, end to end")
        n1 = FlowNode("mill", "Mill")
        f1 = Frame("The mill grinds first.", ["mill"], [], "t = 0 min")
        lp = Loop("A sack of flour, end to end", [fl], [f1])
        """))
        // Indented exactly as a streamed document sometimes arrives.
        #expect(LoopIsland.containsLoop("   lp = Loop(\"A\", [fl], [f1])"))
    }

    @Test("an island of headers and prose contains no loop")
    func findsNoLoop() {
        #expect(!LoopIsland.containsLoop("""
        root = Card([h, p])
        h = CardHeader("Cold start", "Why it is slow")
        p = Prose("The model loads on first use.", [])
        """))
        #expect(!LoopIsland.containsLoop(""))
    }

    /// The word inside a sentence is a word, not a component. A substring
    /// search would have made every island about loops a loop island.
    @Test("Loop( inside a string literal is not a loop")
    func ignoresTheWordInProse() {
        #expect(!LoopIsland.containsLoop("""
        root = Card([p])
        p = Prose("A Loop( in the text is still just text.", [])
        """))
        #expect(!LoopIsland.containsLoop("p = Prose(\"see Loop(x)\")"))
        // And a different component whose name ends in Loop.
        #expect(!LoopIsland.containsLoop("x = MyLoop(\"A\", [], [])"))
    }

    /// The action type the loop's speaker button posts, pinned here because
    /// the island's JS writes the same string and nothing else compares them.
    @Test("the speaker button's action type is speak_line")
    func speakLineActionType() {
        #expect(IslandAction.speakLineType == "speak_line")
        #expect(IslandAction.holdLoopType == "hold_loop")
    }

    @Test("a stale narration callback cannot move a replacement or replay")
    func staleNarrationGenerationIsRejected() {
        #expect(!LoopIsland.acceptsCallback(activeGeneration: 2, callbackGeneration: 1))
        #expect(LoopIsland.acceptsCallback(activeGeneration: 2, callbackGeneration: 2))
        #expect(!LoopIsland.acceptsCallback(activeGeneration: nil, callbackGeneration: 2))
    }

    @Test("replacing or removing the narrated island invalidates its old captions")
    func replacementInvalidatesNarration() {
        let board = UUID()
        #expect(LoopIsland.replacementInvalidatesNarration(
            activeBoardID: board, activeIslandID: "answer", replacementBoardID: board, replacementIslandID: "answer"))
        #expect(!LoopIsland.replacementInvalidatesNarration(
            activeBoardID: board, activeIslandID: "answer", replacementBoardID: board, replacementIslandID: "other"))
        #expect(!LoopIsland.replacementInvalidatesNarration(
            activeBoardID: board, activeIslandID: "answer", replacementBoardID: UUID(), replacementIslandID: "answer"))
    }

    @Test("a scrub only invalidates the narration it addresses")
    func scrubMatchesExactNarrationIdentity() {
        let board = UUID()
        #expect(LoopIsland.matchesNarration(
            boardID: board, islandID: "loop-a", statementID: "play-a",
            narrationBoardID: board, narrationIslandID: "loop-a", narrationStatementID: "play-a"))
        #expect(!LoopIsland.matchesNarration(
            boardID: board, islandID: "loop-b", statementID: "play-b",
            narrationBoardID: board, narrationIslandID: "loop-a", narrationStatementID: "play-a"),
                "scrubbing B must not freeze speaking loop A")
        #expect(!LoopIsland.matchesNarration(
            boardID: UUID(), islandID: "loop-a", statementID: "play-a",
            narrationBoardID: board, narrationIslandID: "loop-a", narrationStatementID: "play-a"))
    }

    @Test("a hold action has an addressed statement without requiring captions")
    func holdStatementID() {
        #expect(LoopIsland.statementID(from: #"{"statementId":"play"}"#) == "play")
        #expect(LoopIsland.statementID(from: "not json") == nil)
    }

    /// Bug 6. The press used to carry only a statement id, and the host said
    /// the island's ONE held sentence — a summary of a figure the person was
    /// about to be walked through frame by frame. Now the press carries the
    /// captions, and the host says them in order.
    @Test("speak_line params decode to the statement id and its captions, in order")
    func speakLineParamsDecode() throws {
        let parsed = try #require(LoopIsland.captions(from: #"{"statementId":"play","captions":["First.","Second."]}"#))
        #expect(parsed.statementID == "play")
        #expect(parsed.captions == ["First.", "Second."])
    }

    /// An island that is not a loop posts no captions, and the app's existing
    /// one-line path has to keep it. `nil` is what says "not a frame
    /// narration — say the held line", so every shape that is not a non-empty
    /// array of strings under a statement id reads as `nil`.
    @Test("params with no captions are not a frame narration")
    func speakLineParamsWithoutCaptions() {
        #expect(LoopIsland.captions(from: #"{"statementId":"play"}"#) == nil)
        #expect(LoopIsland.captions(from: #"{"statementId":"play","captions":[]}"#) == nil)
        #expect(LoopIsland.captions(from: #"{"captions":["First."]}"#) == nil)
        #expect(LoopIsland.captions(from: "not json") == nil)
        #expect(LoopIsland.captions(from: "") == nil)
    }

    /// What the voice enqueues for a set of captions, and which frame each
    /// utterance moves the loop to. `VoiceModel` is in `CanvasMac` and has no
    /// unit tests, so the plan is a pure function here and the app walks it —
    /// the same reason `containsLoop` lives in this type.
    ///
    /// The leading beat is first in the run and moves nothing: it is the
    /// silence before the first syllable, not a frame.
    @Test("the narration is one utterance per caption behind a beat, and frame n starts with caption n")
    func narrationPairsEachCaptionWithItsFrame() {
        let plan = LoopIsland.narration(for: ["One.", "Two.", "Three."])
        #expect(plan.map(\.chunk.text) == [".", "One.", "Two.", "Three."])
        #expect(plan.map(\.frame) == [nil, 0, 1, 2])
        #expect(plan.allSatisfy { !$0.chunk.isMidSentence },
                "every caption is a whole sentence — a mid-sentence chunk loses the pause between frames")
        #expect(LoopIsland.narration(for: []).isEmpty, "nothing to say is not a pause")
    }

    /// Bug 8. The loop leaves its playing state when its LAST utterance has
    /// been played, so the plan's last element has to be something the queue
    /// will really speak. `SpeechQueue.enqueue` returns early on an empty
    /// chunk, so a blank caption at the end would take its `onPlayed` with it
    /// and leave the loop pressed forever.
    @Test("a blank caption is left out of the plan, so the last utterance is one that will be spoken")
    func narrationDropsBlankCaptions() {
        let plan = LoopIsland.narration(for: ["One.", "   ", "Three.", ""])
        #expect(plan.map(\.chunk.text) == [".", "One.", "Three."])
        #expect(plan.map(\.frame) == [nil, 0, 2],
                "the frame a caption belongs to does not move because a neighbour was blank")
        #expect(LoopIsland.narration(for: ["", " "]).isEmpty,
                "captions with no words in them are not a narration")
    }

    /// Bug 8, anchor half. A loop that was held because the person talked
    /// over it is the thing they are talking ABOUT: the frame it stopped on
    /// is what "that" means in the question they are asking now. A loop held
    /// any other way was not interrupted by a question — Stop speaking, the
    /// conversation ending, or a second loop starting are all the person
    /// moving on — and making that block the anchor would point the next
    /// question at a figure nobody asked about.
    @Test("only a barge-in makes the held block the next question's anchor")
    func onlyABargeInAnchorsTheHeldBlock() {
        #expect(LoopIsland.HoldReason.bargeIn.anchorsHeldBlock)
        #expect(!LoopIsland.HoldReason.speechStopped.anchorsHeldBlock)
        #expect(!LoopIsland.HoldReason.replaced.anchorsHeldBlock)
        #expect(!LoopIsland.HoldReason.narrationEnded.anchorsHeldBlock)
    }
}
