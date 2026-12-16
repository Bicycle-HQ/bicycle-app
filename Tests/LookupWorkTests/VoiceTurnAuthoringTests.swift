import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Compose
@testable import VoiceTurn

// Round 1, T12. The island side of the hand-off: the author is given the
// voice model's whole reply as the outline and the context the voice model
// was given for the turn; an island is amended only when the person points at it or it is
// about the same thing; and a silent landing still releases a typed job.

@Suite("voice-turn islands")
struct VoiceTurnAuthoringTests {

    /// The voice request's context blocks for the turn, as `LLMProcessor`
    /// hands them on: no preamble, no turn-plan line.
    private static let blocks = """
        # FILES IN PLAY
        ## Sources/Net/RetryPolicy.swift (whole file, written 2026-09-30)
        let maxAttempts = 3

        # PASTED
        https://example.com/retries

        # IN FLIGHT
        Checking the backoff (2 min)
        """

    private static let reply = "Three tries, then it gives up. The wait doubles each time, from one second."

    private static let context = VoiceTurnContext(
        conversation: [ConversationMessage(role: .user, text: "how do retries work?")],
        blocks: blocks)

    private static func prompt(_ source: AuthoringRunner.Request.Source,
                               needsAnswer: String? = nil) -> String {
        AuthoringRunner.userPrompt(for: AuthoringRunner.Request(
            jobID: "j", source: source, systemPrompt: "S", model: "m", needsAnswer: needsAnswer))
    }

    // MARK: - The author prompt

    @Test("a voice-turn prompt carries the question, the whole reply as the outline, the conversation and the voice's context blocks")
    func voiceTurnPromptCarriesReplyAndVoiceContext() {
        let text = Self.prompt(.voiceTurn(question: "how do retries work?", outline: Self.reply,
                                          context: Self.context))
        #expect(text.contains("Question: how do retries work?"))
        #expect(text.contains(
            "The voice already said this to the person: \(Self.reply)"), "63fb9cdd: the reply is what the voice said")
        #expect(text.contains("Person: how do retries work?"))
        #expect(text.contains(Self.blocks), "the voice's blocks, verbatim")
        #expect(!text.contains("Facts, each with its source"), "no separate facts packet")
    }

    @Test("an amendment from a voice turn carries the reply and the voice's blocks under the current document")
    func voiceTurnAmendCarriesReplyAndVoiceContext() {
        let text = Self.prompt(.amend(existingDocument: "root = Card([])", question: "and the backoff?",
                                      anchorBlockID: nil,
                                      material: .voiceTurn(outline: "It doubles each time.",
                                                           context: Self.context)))
        #expect(text.contains("root = Card([])"))
        #expect(text.contains("Question: and the backoff?"))
        #expect(text.contains(
            "The voice already said this to the person: It doubles each time."))
        #expect(text.contains(Self.blocks))
    }

    @Test("a voice turn with no context blocks says none rather than leaving a bare heading")
    func voiceTurnWithNoBlocksSaysNone() {
        let text = Self.prompt(.voiceTurn(question: "q", outline: "g", context: VoiceTurnContext()))
        #expect(text.contains("Conversation:\nnone"))
        #expect(text.contains("this turn:\nnone"))
    }

    @Test("the agent's answer to a voice-turn island's NEEDS line is marked as checked in the code")
    func needsAnswerIsMarkedChecked() {
        let text = Self.prompt(.voiceTurn(question: "q", outline: "g", context: Self.context),
                               needsAnswer: "maxAttempts is 3 in RetryPolicy.swift.")
        #expect(text.contains("Answer to what you needed:"))
        #expect(text.contains("Mark facts that came from this answer as checked in the code."))
    }

    @Test("the other sources' prompts are unchanged by the new kind")
    func otherSourcesUnchanged() {
        let text = Self.prompt(.followUp(question: "why?", parentDocument: "doc", anchorText: nil))
        #expect(!text.contains("Expand this outline"))
        #expect(text.contains("Follow-up question: why?"))
    }

    // MARK: - Typed jobs

    private static func run(lane: TurnLane) -> WorkRun {
        var run = WorkRun(
            id: UUID(), brief: "b", cwd: "/tmp", parentSessionID: "p", verb: .claude,
            scope: .board(id: UUID(), sessionID: "s"),
            startedAt: Date(timeIntervalSince1970: 0), state: .running, finishedAt: nil)
        run.lane = lane
        return run
    }

    @Test("a silent landing still clears the typed job")
    func silentLandingClearsTypedJob() {
        var jobs = TypedJobScopes()
        let job = UUID()
        jobs.note(job, startedBy: Self.run(lane: .typed))
        #expect(jobs.count == 1)
        #expect(jobs.land(job, line: nil) == nil)
        #expect(jobs.count == 0)
    }

    @Test("a spoken landing returns the line and the typed scope, once")
    func spokenLandingReturnsScope() {
        var jobs = TypedJobScopes()
        let job = UUID()
        let run = Self.run(lane: .typed)
        jobs.note(job, startedBy: run)
        let landing = jobs.land(job, line: "It is on the canvas.")
        #expect(landing?.line == "It is on the canvas.")
        #expect(landing?.typedScope == run.scope)
        #expect(jobs.count == 0)
        #expect(jobs.land(job, line: "again")?.typedScope == nil)
    }

    @Test("a spoken run's job is never noted")
    func spokenRunIsNotNoted() {
        var jobs = TypedJobScopes()
        jobs.note(UUID(), startedBy: Self.run(lane: .spoken))
        #expect(jobs.count == 0)
    }

    // MARK: - F3a: a second answer is its own section, and nothing it wrote is dropped

    @Test("a voice-turn amendment asks for its own section at the end: divider, then answer")
    func voiceTurnAmendAsksForAnAppendedSection() {
        let voice = Self.prompt(.amend(existingDocument: "root = Card([])", question: "and the backoff?",
                                       anchorBlockID: "s1",
                                       material: .voiceTurn(outline: "It doubles.", context: Self.context)))
        #expect(voice.contains("Placement: a new section at the end of root"))
        #expect(!voice.contains("Question to place at the end"))
        let lookup = Self.prompt(.amend(existingDocument: "root = Card([])", question: "and the backoff?",
                                        anchorBlockID: "s1",
                                        material: .lookup(detail: "d", facts: "[]", terms: [], units: [])))
        #expect(!lookup.contains("Placement: a new section"), "an anchored click still lands after its block")
        // 1b454d91: the voice's words lead the section, so no question heading.
        #expect(!AuthoringRunner.houseRules.contains(#"`<id>Q = TextContent(<the question verbatim>, "small-heavy")`"#))
        #expect(AuthoringRunner.houseRules.contains("`<id>Rule = Separator()`"))
    }

    @Test("an amendment's statements that nothing names are added to root instead of dropped")
    @MainActor
    func amendmentShowsEveryStatementItAdded() throws {
        let previous = """
            root = Card([h, s1])
            h = CardHeader("Retries", "How the client retries")
            s1 = Prose("Three tries, then it gives up.", [])
            """
        let model = """
            root = Card([h, s1, ans])
            h = CardHeader("Retries", "How the client retries")
            s1 = Prose("Three tries, then it gives up.", [])
            ans = Prose("The wait doubles each time.", [])
            whyBreak = Prose("A fixed wait hammers a server that is already down.", [])
            pipeline = Flow([n1], [], "One retry")
            n1 = FlowNode("n1", "Client", "")
            """
        let landed = try #require(AuthoringCoordinator.amended(
            previous: previous, model: model, anchorBlockID: nil, trace: { _ in }))
        let root = try #require(landed.components(separatedBy: "\n").first { $0.hasPrefix("root =") })
        #expect(root == "root = Card([h, s1, ans, whyBreak, pipeline])")
        #expect(AuthoringCoordinator.errors(in: landed).unshown.isEmpty)
    }
}

