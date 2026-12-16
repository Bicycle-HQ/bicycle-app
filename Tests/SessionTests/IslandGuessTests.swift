import Foundation
import Testing
@testable import Base

// VOI-137: what the host makes of a committed guess.
//
// The reader picks one of a `Reveal`'s choices and the page posts
// `{"statementId": …, "choice": …, "correct": …}` through the same bridge
// `open_evidence` and `speak_line` ride. `AppModel` turns that into a journal
// row and nothing else — it is not a turn — and `AppModel` has no unit tests,
// so every rule about what the params MEAN is a pure function here, the way
// `EvidenceLink` and `LoopIsland` own theirs.
@Suite("IslandGuess")
struct IslandGuessTests {

    @Test("the action type a committed choice posts")
    func actionType() {
        #expect(IslandAction.guessType == "guess")
    }

    @Test("a committed choice decodes to the statement, the choice and the verdict")
    func decodesAGuess() {
        let guess = IslandGuess(paramsJSON: #"{"statementId":"rv","choice":"About 1 in 2","correct":false}"#)
        #expect(guess == IslandGuess(statementID: "rv", choice: "About 1 in 2", correct: false))
    }

    @Test("a right answer decodes as a right one")
    func decodesACorrectGuess() {
        let guess = IslandGuess(paramsJSON: #"{"statementId":"ask","choice":"About 1 in 6","correct":true}"#)
        #expect(guess?.correct == true)
        #expect(guess?.choice == "About 1 in 6")
    }

    /// A params object short of any one field is not a guess. Half a guess
    /// journaled is a prior the check would read back as a sentence with a
    /// hole in it, which is worse than no prior at all.
    @Test("params missing any one field are not a guess")
    func missingFieldIsNil() {
        #expect(IslandGuess(paramsJSON: #"{"choice":"a","correct":true}"#) == nil)
        #expect(IslandGuess(paramsJSON: #"{"statementId":"rv","correct":true}"#) == nil)
        #expect(IslandGuess(paramsJSON: #"{"statementId":"rv","choice":"a"}"#) == nil)
        #expect(IslandGuess(paramsJSON: #"{"statementId":"  ","choice":"a","correct":true}"#) == nil)
        #expect(IslandGuess(paramsJSON: #"{"statementId":"rv","choice":"","correct":true}"#) == nil)
        #expect(IslandGuess(paramsJSON: "") == nil)
        #expect(IslandGuess(paramsJSON: "not json at all") == nil)
    }

    /// The question is not in the params — the page sends the id of the
    /// statement that asked it. It is read off the island's own document at
    /// the moment the guess is recorded, because that is the only moment the
    /// document is certainly still the one the person answered.
    @Test("the question is read off the Reveal the guess names")
    func questionFromDocument() {
        let document = """
        root = Card([ask, claimEvidence])
        ask = Reveal("Out of everyone who tests positive, what share actually has it?", choices, "About 1 in 6", "100 true positives against 495 false ones.", [claim])
        choices = ["About 1 in 2", "About 1 in 6", "About 1 in 20"]
        claim = Prose("Of 10,000 people screened, 100 have the condition.", [])
        """
        #expect(IslandGuess.question(of: "ask", in: document)
                == "Out of everyone who tests positive, what share actually has it?")
        // A statement that is not a Reveal asked nothing.
        #expect(IslandGuess.question(of: "choices", in: document) == nil)
        #expect(IslandGuess.question(of: "nope", in: document) == nil)
    }

    @Test("an escaped quote in the question comes back as a quote")
    func questionUnescapes() {
        let document = #"q = Reveal("What does \"fast\" cost?", cs, "a", "b", [g])"#
        #expect(IslandGuess.question(of: "q", in: document) == #"What does "fast" cost?"#)
    }
}
