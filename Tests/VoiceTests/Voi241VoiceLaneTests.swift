import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import Compose
@testable import Decide
@testable import CanvasAssembly
@testable import TestSupport

/// What the voice model sees after noise turns and cut replies, the repeat request that is not a question,
/// the open closing question, the first sentence that answers, and the best guess at partly understood words.
@Suite("VOI-241 voice lane: clean history, open questions, best guess")
struct Voi241VoiceLaneTests {

    typealias W = DecideWiringTests

    static let template = Decide.Line.unintelligible("We generally get a ten thousand feet overview of the system.")

    static func user(_ text: String) -> ConversationMessage { ConversationMessage(role: .user, text: text) }
    static func assistant(_ text: String) -> ConversationMessage { ConversationMessage(role: .assistant, text: text) }

    static func plan(_ budget: Decide.VoiceBudget, pieces: [Decide.Piece] = [], intent: Decide.Intent = .answer)
        -> Decide.TurnPlan {
        Decide.TurnPlan(intent: intent, pieces: pieces + [Decide.Piece(id: "voice", channel: "voice", content: .voice)],
                        placement: .none, voiceBudget: budget, offer: nil, actions: [], walk: nil,
                        grounding: .covered, source: .final, version: 1, actor: .localPerson)
    }

    // MARK: - 1. Clean history

    @Test("1. noise turns and repeat requests leave the model messages after an understood turn; the input is unchanged")
    func noiseTurnsLeaveModelMessages() {
        let guess = "Did you mean: give you an overview of the system?"
        let stored = [
            Self.user("what is the end of turn detector"),
            Self.assistant("It decides when you have finished speaking."),
            Self.user("we generally get a ten thousand feet"),
            Self.assistant(Self.template),
            Self.user("mm hmm the the"),
            Self.user("council crowd tax"),
            Self.assistant(guess),
            Self.user("what is smart turn"),
        ]
        let seen = ReplyProcessor.modelMessages(stored, canvasRepeats: [guess], noiseTurns: ["mm hmm the the"],
                                              keepLastRepeat: false)
        #expect(seen.map(\.text) == ["what is the end of turn detector",
                                     "It decides when you have finished speaking.",
                                     "what is smart turn"])
        #expect(stored.count == 8, "the stored history is not changed")
        // A yes to the guess keeps the guess and the words it was about.
        let accepted = stored.dropLast() + [Self.user("yes")]
        let kept = ReplyProcessor.modelMessages(Array(accepted), canvasRepeats: [guess], noiseTurns: [],
                                              keepLastRepeat: true)
        #expect(kept.suffix(3).map(\.text) == ["council crowd tax", guess, "yes"])
        #expect(!kept.contains { $0.text == Self.template })
    }

    // MARK: - 2. The cut marker

    @Test("2. the not-heard marker never reaches the model as reply text; a plan note says where hearing stopped")
    func markerNeverReachesTheModel() {
        let marker = SpokenReplyHistory.notHeardMarker
        let stored = [
            Self.user("explain the harness"),
            Self.assistant("The harness runs the agent. \(marker) It reports back through a socket."),
            Self.user("ok"),
            Self.assistant("\(marker) Nothing of this was heard."),
            Self.user("and then?"),
        ]
        let seen = ReplyProcessor.modelMessages(stored, canvasRepeats: [], noiseTurns: [], keepLastRepeat: false)
        #expect(!seen.contains { $0.text.contains(marker) })
        #expect(seen[1].text == "The harness runs the agent. It reports back through a socket.",
                "the whole reply stays, so its length is not copied")
        let note = try? #require(ReplyProcessor.cutReplyNote(stored))
        #expect(note?.contains("The harness runs the agent.") == true)
        #expect(note?.contains("heard none of it") == true)
        #expect(note?.contains(marker) == false)
    }

    // MARK: - 3. Repeat requests are not questions

    @Test("3. a repeat request is not an unanswered question; a real question still is")
    func repeatRequestIsNotADroppedQuestion() {
        let fresh = Self.plan(.full)
        let afterTemplate = [Self.user("mumble"), Self.assistant(Self.template), Self.user("what is smart turn")]
        #expect(Decide.Line.isRepeatRequest(Self.template))
        #expect(!DecideProcessor.questionDropped(lastReplyAsked: DecideProcessor.lastReplyAsked(afterTemplate),
                                              plan: fresh, answers: nil))
        let guess = "Did you mean the overview?"
        let afterGuess = [Self.user("mumble"), Self.assistant(guess), Self.user("what is smart turn")]
        #expect(!DecideProcessor.lastReplyAsked(afterGuess, canvasRepeats: [guess]))
        let afterQuestion = [Self.user("explain"), Self.assistant("It has three parts. Want the first one?"),
                             Self.user("what is smart turn")]
        #expect(DecideProcessor.questionDropped(lastReplyAsked: DecideProcessor.lastReplyAsked(afterQuestion),
                                             plan: fresh, answers: nil))
    }

    // MARK: - 4 and 5. The gist's lines

    @Test("4–5. gist lines: no generic closing question, and a first sentence that answers")
    func gistLinesAskOpenlyAndAnswerFirst() {
        let island = Decide.Piece(id: "island", channel: "island", content: .island(request: "explain"))
        for pieces in [[island], []] {
            let prompt = ReplyProcessor.voicePrompt(Self.plan(.gistAndNudge, pieces: pieces), ran: [], board: .empty,
                                                  canRecall: false)
            #expect(!prompt.contains("names that part"), "\(prompt)")
            #expect(!prompt.contains("about the topic"), "\(prompt)")
            #expect(!prompt.contains("deeper into?"), "\(prompt)")
            #expect(prompt.contains(ReplyProcessor.firstSentenceLine), "\(prompt)")
        }
        let short = ReplyProcessor.voicePrompt(Self.plan(.full), ran: [], board: .empty, canRecall: false)
        #expect(!short.contains("ask about the topic itself"))
    }

    // MARK: - Best guess

    @Test("guess: partly understood words get the voice's best guess; below the floor the fixed repeat request")
    func partlyUnderstoodGetsAGuess() {
        func answers(_ intelligible: Double) -> JevAnswers {
            JevAnswers(requestIntelligible: intelligible, turnKind: .init(.noise, confidence: 0.41))
        }
        let words = "We generally get a ten thousand feet overview of the system."
        let turn = Decide.Turn(id: UUID(), text: words, by: .localPerson, source: .speech, anchors: [], at: Date())
        let guessed = Decide.plan(.turn(turn, answers(0.40), moment: .final, previous: nil), .empty, .shipped, channels: .shipped)
        #expect(guessed.voiceBudget == .guessMeaning)
        #expect(guessed.pieces.map(\.content) == [.voice])
        #expect(guessed.actions.isEmpty)
        let lost = Decide.plan(.turn(turn, answers(0.2), moment: .final, previous: nil), .empty, .shipped, channels: .shipped)
        #expect(lost.pieces.map(\.content) == [.line(Decide.Line.unintelligible(words))])
    }

    @Test("guess wiring: the voice is told to guess, the guess is held as a meaning offer and is not a dropped question")
    func guessWiring() async throws {
        let words = "We generally get a ten thousand feet overview of the system."
        let guess = "Did you mean: give you a ten-thousand-feet overview of the system?"
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([guess]),
                                                  ToolMarkupTests.textStream(["Smart Turn detects the end of a turn."])])
        var unclear = W.answers(.noise)
        unclear.requestIntelligible = 0.4
        let rig = await W.rig(sender: sender, router: W.JevRouter([unclear, W.answers(.respond)]))
        let frames = await W.turn(words, rig)
        #expect(W.spoken(frames).contains("Did you mean"))
        let system = try BoardEvidenceTests.systemText(try #require(sender.requests.first))
        #expect(system.contains(ReplyProcessor.guessMeaningLine))
        #expect(ReplyProcessor.guessMeaningLine.contains("Say it in English."))
        #expect(!ReplyProcessor.askToRepeatLine.contains("their language"))
        #expect(await rig.llm.heldOfferForTests?.kind
                == .meaning(heard: words, guess: "give you a ten-thousand-feet overview of the system"))

        // The next, understood turn: the guess and its words are gone from the model's messages, and the
        // guess is not a dropped question.
        let ended = await W.ends(rig)
        await rig.pipeline.push(LLMRequestFrame(messages: [Self.user(words), Self.assistant(guess),
                                                           Self.user("what is smart turn")],
                                                userUtterance: "what is smart turn"))
        _ = await waitUntil(6) { await W.ends(rig) > ended }
        await rig.pipeline.settle()
        let second = try #require(sender.requests.dropFirst().first)
        let body = String(decoding: try #require(second.httpBody), as: UTF8.self)
        #expect(!body.contains("Did you mean"), "\(body)")
        #expect(!body.contains("ten thousand feet"))
        #expect(!(try BoardEvidenceTests.systemText(second)).contains(ReplyProcessor.droppedQuestionLine))
    }

    @Test("history wiring: the template and the cut marker never reach the voice request")
    func historyWiring() async throws {
        let sender = W.sender("Smart Turn detects the end of a turn.")
        let rig = await W.rig(sender: sender, router: W.JevRouter([W.answers(.respond)]))
        let marker = SpokenReplyHistory.notHeardMarker
        let ended = await W.ends(rig)
        await rig.pipeline.push(LLMRequestFrame(messages: [
            Self.user("explain the harness"),
            Self.assistant("The harness runs the agent. \(marker) It reports back."),
            Self.user("mumble mumble"),
            Self.assistant(Self.template),
            Self.user("what is smart turn"),
        ], userUtterance: "what is smart turn"))
        _ = await waitUntil(6) { await W.ends(rig) > ended }
        await rig.pipeline.settle()
        let request = try #require(sender.requests.first)
        let body = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(!body.contains("not heard from here"))
        #expect(!body.contains("make sense of it"))
        #expect(!body.contains("mumble mumble"))
        #expect(body.contains("The harness runs the agent."))
        let system = try BoardEvidenceTests.systemText(request)
        #expect(!system.contains(ReplyProcessor.droppedQuestionLine))
    }

    @Test("guess yes: a yes to a guessed work request reaches the decider as the guessed words and dispatches")
    func yesRunsTheGuessedRequest() async throws {
        let words = "loo kin to why the pace guard drops images"
        let guess = "Did you mean: look into why the paste guard drops images?"
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([guess]),
                                                  ToolMarkupTests.textStream(["Unused."])])
        var unclear = W.answers(.noise)
        unclear.requestIntelligible = 0.4
        // Jev gives no answer about the yes (nil): the word list decides, as the fallback.
        let router = W.JevRouter([unclear, nil, W.answers(.doWork, needsWork: 0.9, taskSpecified: 0.9)])
        let rig = await W.rig(sender: sender, router: router)
        _ = await W.turn(words, rig)
        await W.played(guess, rig)

        let frames = await W.turn("yes", rig)
        let inputs = await router.finalInputs
        #expect(inputs.count == 3)
        #expect(inputs.last?.utterance == "look into why the paste guard drops images", "\(inputs.last?.utterance ?? "")")
        #expect(W.calls(frames).map(\.name) == [VoiceTool.sendToSession.name], "the guessed work is dispatched")
        #expect(sender.requests.count == 1, "no voice-only answer to the yes")
        #expect(await rig.llm.heldOfferForTests == nil)
        #expect(ReplyProcessor.guessedRequest(from: "Did you mean the overview?") == "the overview")
        #expect(ReplyProcessor.guessedRequest(from: "¿Quisiste decir el resumen?") == "¿Quisiste decir el resumen")
    }

    @Test("guess yes by Jev: a non-English yes that Jev accepts runs the guessed words")
    func jevAcceptsANonEnglishYes() async throws {
        let words = "loo kin to why the pace guard drops images"
        let guess = "Did you mean: look into why the paste guard drops images?"
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([guess]),
                                                  ToolMarkupTests.textStream(["Unused."])])
        var unclear = W.answers(.noise)
        unclear.requestIntelligible = 0.4
        let router = W.JevRouter([unclear, W.answers(.answerToOffer, accepts: 0.92),
                                  W.answers(.doWork, needsWork: 0.9, taskSpecified: 0.9)])
        let rig = await W.rig(sender: sender, router: router)
        _ = await W.turn(words, rig)
        await W.played(guess, rig)

        let frames = await W.turn("haan", rig)
        let inputs = await router.finalInputs
        #expect(inputs.count == 3)
        #expect(inputs.dropFirst().first?.utterance == "haan", "Jev is asked about the reply itself")
        #expect(inputs.dropFirst().first?.pendingOffer?.offer == guess)
        #expect(inputs.last?.utterance == "look into why the paste guard drops images", "\(inputs.last?.utterance ?? "")")
        #expect(W.calls(frames).map(\.name) == [VoiceTool.sendToSession.name], "the guessed work is dispatched")
        #expect(await rig.llm.heldOfferForTests == nil)
    }

    @Test("guess no by Jev: an English yes word that Jev does not accept leaves the turn as spoken")
    func jevDeclinesTheGuess() async throws {
        let words = "loo kin to why the pace guard drops images"
        let guess = "Did you mean: look into why the paste guard drops images?"
        let sender = ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([guess]),
                                                  ToolMarkupTests.textStream(["Right, go on."])])
        var unclear = W.answers(.noise)
        unclear.requestIntelligible = 0.4
        let router = W.JevRouter([unclear, W.answers(.respond, accepts: 0.05), W.answers(.respond, accepts: 0.05)])
        let rig = await W.rig(sender: sender, router: router)
        _ = await W.turn(words, rig)
        await W.played(guess, rig)

        let frames = await W.turn("right", rig)
        let inputs = await router.finalInputs
        #expect(!inputs.map(\.utterance).contains("look into why the paste guard drops images"),
                "\(inputs.map(\.utterance))")
        #expect(inputs.last?.utterance == "right")
        #expect(W.calls(frames).isEmpty, "nothing is dispatched")
    }
}
