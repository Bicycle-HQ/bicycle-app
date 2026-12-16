import Foundation
import Testing
@testable import Stage

// What the staged plan says about a whiteboard process belongs to its turn.

@Suite("Whiteboard process intent is per turn (VOI-230 C)")
struct WalkTurnScopeTests {

    @Test("a staged process plan whose drawing never happened does not shape the next turn")
    func pendingClearedAtTurnStart() {
        let intent = WhiteboardProcessIntent()
        intent.turnStarted()
        intent.record(autoplay: true)
        intent.turnStarted()
        #expect(intent.process(question: "draw the login flow") == (false, nil, false))
    }

    @Test("a script plays on its own only while the turn that asked for it is current")
    func scriptAutoplayOnlyInItsTurn() {
        let intent = WhiteboardProcessIntent()
        intent.turnStarted()
        intent.record(autoplay: true)
        #expect(intent.process(question: "walk me through BFS in five steps") == (true, 5, false))
        #expect(intent.takeScriptAutoplay())

        intent.record(autoplay: true)
        _ = intent.process(question: "animate BFS")
        intent.turnStarted()
        #expect(intent.takeScriptAutoplay() == false, "the drawing landed after the next turn began")
    }
}
