import Foundation
import Testing
@testable import Base

/// A reply that recites three or more items is spoken as its gist and the items go to an island; a sentence
/// that announces work without doing it loses that clause.
struct SpokenShapeTests {

    /// The voice read a three-part numbered list aloud.
    @Test("v57 turn 13: a parenthesised (1) (2) (3) list becomes the gist plus three items")
    func v57TurnThirteen() {
        let reply = "So to actually support images in the voice flow, the work is roughly three things: "
            + "(1) the classifier admits image kinds instead of refusing, "
            + "(2) the pipeline has a way to carry that image into the turn — either as a multimodal attachment "
            + "to the voice model or as a reference the agent can read, and "
            + "(3) the gate seals that image onto the brief, the same way it does for files."
        let shape = SpokenShape.shape(reply)
        #expect(shape.spoken == "So to actually support images in the voice flow, the work is roughly three things.")
        #expect(shape.islandItems == [
            "the classifier admits image kinds instead of refusing",
            "the pipeline has a way to carry that image into the turn — either as a multimodal attachment "
                + "to the voice model or as a reference the agent can read",
            "the gate seals that image onto the brief, the same way it does for files",
        ])
    }

    @Test("v57: a plain answer with no list and no promise is unchanged", arguments: [
        "No. That's the only image check, but nothing after it reads image data, so a screenshot paste would just do nothing.",
        "There are two things: the parser and the planner.",
        "Yeah, that's right. The first pass was slower, and the second one was fine.",
        "If you want, I'll look into it.",
    ])
    func unchanged(_ reply: String) {
        let shape = SpokenShape.shape(reply)
        #expect(shape.spoken == reply)
        #expect(shape.islandItems == nil)
    }

    /// The voice said it would trace the code and nothing was dispatched.
    @Test("v57: a trailing 'so let me trace…' clause is stripped")
    func v57LetMeTrace() {
        let shape = SpokenShape.shape(
            "That's about what the actual implementation needs, so let me trace the real code path before I answer.")
        #expect(shape.spoken == "That's about what the actual implementation needs.")
        #expect(shape.islandItems == nil)
    }

    @Test("promise sentences are dropped or cut back to what was actually said", arguments: [
        ("I'll dispatch that to the coding session.", ""),
        ("Good question. I'll draw it on the board.", "Good question."),
        ("It reads the paste first. Let me look into the rest.", "It reads the paste first."),
        ("Right, and I'm going to check the log.", "Right."),
    ])
    func promisesStripped(_ reply: String, _ expected: String) {
        let shape = SpokenShape.shape(reply)
        #expect(shape.spoken == expected)
        #expect(shape.islandItems == nil)
    }

    @Test("spoken list forms become a gist plus items", arguments: [
        ("There are a few steps. First, the classifier reads the paste. Second, the gate checks the kind. Third, the brief carries it.",
         "There are a few steps.",
         ["the classifier reads the paste", "the gate checks the kind", "the brief carries it"]),
        ("It comes down to three parts: one, the parser; two, the planner; three, the drawer.",
         "It comes down to three parts.",
         ["the parser", "the planner", "the drawer"]),
        ("There are four things: the parser, the planner, the drawer and the sink.",
         "There are four things.",
         ["the parser", "the planner", "the drawer", "the sink"]),
        ("Here's the plan.\n1. Check the seed budget.\n2. Read the log.\n3. Rerun the build.",
         "Here's the plan.",
         ["Check the seed budget", "Read the log", "Rerun the build"]),
        ("The classifier refuses images. Also, the pipeline drops them. Also, the gate never seals them.",
         "There are three parts to this.",
         ["The classifier refuses images", "the pipeline drops them", "the gate never seals them"]),
        ("Three things matter: the seed, the log, and the build. I'll look into the first one.",
         "Three things matter.",
         ["the seed", "the log", "the build"]),
    ])
    func lists(_ reply: String, _ gist: String, _ items: [String]) {
        let shape = SpokenShape.shape(reply)
        #expect(shape.spoken == gist)
        #expect(shape.islandItems == items)
    }

    @Test("text after the list stays in the spoken gist")
    func trailingTextKept() {
        let shape = SpokenShape.shape(
            "The fix has three parts: (1) admit images, (2) carry them, (3) seal them. It's a small change.")
        #expect(shape.spoken == "The fix has three parts. It's a small change.")
        #expect(shape.islandItems == ["admit images", "carry them", "seal them"])
    }
}
