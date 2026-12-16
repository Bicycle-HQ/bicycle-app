import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import CanvasAssembly
@testable import Compose
@testable import Decide
@testable import TestSupport

/// A withdrawn drawing, a barge-in during the final-plan wait, the walk cursor's cue order, the only-words
/// filter, the work-claim filter, the walk-end question, a repeated sentence's cue, the plan lines and the
/// English rules that must only be fallbacks.
@Suite("Wave 4 review fixes")
struct Wave4ReviewFixTests {

    // MARK: - Doubles

    /// Answers the pause call at once and the final call with `final`, held until `release` when `held`.
    actor PauseFinalRouter: VoiceTurnRouting {
        let pause: JevAnswers?
        let final: JevAnswers?
        let held: Bool
        private var waiter: CheckedContinuation<Void, Never>?
        private var released = false
        private(set) var pauseCalls = 0

        init(pause: JevAnswers?, final: JevAnswers?, held: Bool = false) {
            self.pause = pause
            self.final = final
            self.held = held
        }

        func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
            switch moment {
            case .pause:
                pauseCalls += 1
                return pause
            case .final:
                if held, !released { await withCheckedContinuation { waiter = $0 } }
                return final
            case .early, .post, .explain:
                return nil
            }
        }

        func release() {
            released = true
            waiter?.resume()
            waiter = nil
        }
    }

    final class Presented: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [PresentationRequest] = []
        func append(_ request: PresentationRequest) { lock.lock(); stored.append(request); lock.unlock() }
        var requests: [PresentationRequest] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    static func answers(_ kind: JevAnswers.TurnKind = .respond, place: JevAnswers.NamedPlace? = nil) -> JevAnswers {
        JevAnswers(requestIntelligible: 0.95, turnKind: .init(kind, confidence: 0.9), needsWork: 0.05,
                   namedPlace: place.map { .init($0, confidence: 0.9) },
                   answerSize: .init(score: 1, confidence: 0.9),
                   contextCoverage: .init(.complete, confidence: 0.9))
    }

    static func llm(sender: any VoiceStreaming, router: any VoiceTurnRouting, presenter: Presented? = nil,
                    lateWait: Duration = ReplyProcessor.defaultLateWait) -> VoiceTurnNode {
        VoiceTurnNode(sender: sender, credential: LLMProcessorTests.credential(),
                     context: { BoardEvidenceTests.base() }, router: router, speculativeJev: true,
                     presenter: presenter.map { log in { @Sendable request in log.append(request) } },
                     lateWait: lateWait, trace: { _ in })
    }

    /// Speech, the partial, silence (the pause call), then the request with the same words.
    static func speak(_ utterance: String, _ llm: VoiceTurnNode, _ rig: ScriptedPipeline,
                      router: PauseFinalRouter) async {
        await rig.pipeline.push(TurnPathRound2Tests.speech())
        await rig.pipeline.push(InterimTranscriptionFrame(text: utterance))
        for _ in 0..<3 { await rig.pipeline.push(TurnPathRound2Tests.silence()) }
        await rig.settle()
        _ = await waitUntil { await router.pauseCalls == 1 }
        await llm.speculativeJev?.settled()
        await rig.pipeline.push(LLMRequestFrame(messages: [ConversationMessage(role: .user, text: utterance)],
                                                userUtterance: utterance))
    }

    static func sender(_ text: String) -> ToolMarkupTests.TextsSender {
        ToolMarkupTests.TextsSender([ToolMarkupTests.textStream([text])])
    }

    // MARK: - 1. The pause plan's drawing stands against a late final plan

    // The pause plan's drawing is requested and the final plan's island is not.
    @Test("1. the pause plan draws, the final plan says island only: the drawing stands, no island")
    func pauseDrawingStandsAgainstFinalPlan() async throws {
        let router = PauseFinalRouter(pause: Self.answers(place: .whiteboard), final: Self.answers(place: .island))
        let llm = Self.llm(sender: Self.sender("The cache fills on a miss. It keeps the newest entries."),
                           router: router)
        let rig = await TurnPathRound2Tests.rig(llm)
        await Self.speak("how does the cache get filled", llm, rig, router: router)
        _ = await waitUntil(6) { await TurnPathRound2Tests.ends(rig) >= 1 }
        try await Task.sleep(for: .milliseconds(300))
        await rig.settle()

        let shown = TurnProgramWiringTests.presentations(await rig.frames(at: 1))
        #expect(shown.contains { $0.place != .island }, "requested: \(shown.map(\.place))")
        #expect(!shown.contains { $0.place == .island }, "requested: \(shown.map(\.place))")
    }

    // MARK: - 2. A barge-in during the final-plan wait presents nothing

    @Test("2. a barge-in during the final-plan wait: no island or drawing reaches the presenter")
    func bargeInDuringFinalWaitPresentsNothing() async throws {
        let presented = Presented()
        let router = PauseFinalRouter(pause: nil, final: Self.answers(place: .island), held: true)
        let llm = Self.llm(sender: Self.sender("The cache fills on a miss. It keeps the newest entries."),
                           router: router, presenter: presented, lateWait: .seconds(2))
        let rig = await TurnPathRound2Tests.rig(llm)
        await Self.speak("how does the cache get filled", llm, rig, router: router)
        #expect(await waitUntil(4) { await rig.types(at: 1).contains("LLMTextFrame") })
        try await Task.sleep(for: .milliseconds(300))
        await rig.pipeline.interrupt(reason: .bargeIn)
        try await Task.sleep(for: .milliseconds(2_400))
        await router.release()
        try await Task.sleep(for: .milliseconds(400))

        #expect(presented.requests.isEmpty, "presented: \(presented.requests.map(\.place))")
    }

    // MARK: - 3. The walk cursor follows cues in order and never goes back

    static let walkRoot = Address(surface: "I1")
    static let blocks = (0..<6).map { Address(surface: "I1", part: "b\($0)") }

    static func walkStore() async -> WalkStore {
        let store = WalkStore(trace: { _ in })
        await store.push(Walk(root: walkRoot, steps: blocks, autoplay: true), for: .localPerson)
        return store
    }

    @Test("3. cue(3), a cut, then a late cue(4): the cursor stays at the last block heard in full")
    func lateCueAfterCutDoesNotMove() async {
        let store = await Self.walkStore()
        store.send(.cue(Self.blocks[3], for: .localPerson))
        store.send(.cut(speechWasPlaying: true))
        store.send(.cue(Self.blocks[4], for: .localPerson))
        await store.drain()
        #expect(await store.walk(root: Self.walkRoot, for: .localPerson)?.cursor == 2)
    }

    @Test("3. a cue never moves the cursor backwards")
    func cueNeverMovesBack() async {
        let store = await Self.walkStore()
        store.send(.cue(Self.blocks[4], for: .localPerson))
        store.send(.cue(Self.blocks[2], for: .localPerson))
        await store.drain()
        #expect(await store.walk(root: Self.walkRoot, for: .localPerson)?.cursor == 4)
    }

    @Test("3. a new reply's cues move the cursor again after a cut")
    func cuesMoveAgainAfterANewReply() async {
        let store = await Self.walkStore()
        store.send(.cue(Self.blocks[3], for: .localPerson))
        store.send(.cut(speechWasPlaying: true))
        store.send(.replyEnded)
        store.send(.cue(Self.blocks[3], for: .localPerson))
        await store.drain()
        #expect(await store.walk(root: Self.walkRoot, for: .localPerson)?.cursor == 3)
    }

    // MARK: - 4. Only markup goes, never words

    /// The filter fed in small pieces, as a stream arrives.
    static func streamed(_ text: String, piece: Int = 3) -> String {
        var filter = OnlyWordsFilter()
        var out = ""
        var rest = Substring(text)
        while !rest.isEmpty {
            out += filter.feed(String(rest.prefix(piece)))
            rest = rest.dropFirst(piece)
        }
        return out + filter.finish()
    }

    @Test("4. comparisons and generics are words", arguments: [
        "if a<b, return a",
        "a<b and b>c",
        "Use a List<String> here.",
        "x < y and y > z",
    ])
    func comparisonsAreWords(_ text: String) {
        #expect(OnlyWordsFilter.strip(text) == text)
        #expect(Self.streamed(text) == text)
    }

    @Test("4. a generic type does not stall speech: the words before and after it come out as they stream")
    func genericDoesNotStall() {
        var filter = OnlyWordsFilter()
        var out = filter.feed("Use a List<String")
        out += filter.feed(String(repeating: " and then some more words", count: 3))
        #expect(out.contains("List<String and then"), "released: \(out)")
    }

    @Test("4. a formatting tag goes and its words stay")
    func formattingTagKeepsWords() {
        #expect(OnlyWordsFilter.strip("It is <em>very</em> fast.") == "It is very fast.")
        #expect(Self.streamed("It is <b>very</b> fast.") == "It is very fast.")
    }

    @Test("4. a tool call written as text goes with its content (hand run v8)")
    func toolCallGoesWhole() {
        let text = #"I'll put it on an island. <invoked name="open_island">island-activity</invoked> Here it is."#
        for out in [OnlyWordsFilter.strip(text), Self.streamed(text)] {
            #expect(!out.contains("invoked") && !out.contains("island-activity") && !out.contains("<"), "\(out)")
            #expect(out.contains("I'll put it on an island.") && out.contains("Here it is."))
        }
    }

    // MARK: - 5. No English word list cuts true sentences

    @Test("5. a true sentence about agents is spoken on a plan that sends no work")
    func agentSentenceIsSpoken() async throws {
        let sentence = "Each agent sends its result back to the planner."
        let router = DecideWiringTests.JevRouter([DecideWiringTests.answers(.respond, size: 0)])
        let rig = await DecideWiringTests.rig(sender: Self.sender(sentence), router: router)
        let frames = await DecideWiringTests.turn("how do the agents report back?", rig)
        #expect(DecideWiringTests.spoken(frames).contains(sentence))
    }

    // MARK: - 6. The walk-end question holds an offer

    static let i1Blocks = [Address(surface: "I1", part: "b1"), Address(surface: "I1", part: "b2")]

    static func heardWalkBoard() -> Decide.BoardState {
        var stacks = WalkStacks()
        stacks.push(Walk(root: walkRoot, steps: i1Blocks, cursor: 1), for: .localPerson)
        return Decide.BoardState(
            islandInView: "I1", subjectIsland: "I1", subjectBlocks: i1Blocks,
            places: [.init(key: "P1", address: walkRoot, label: "the overview", kind: .island),
                     .init(key: "P2", address: i1Blocks[0], label: "the outline", kind: .block),
                     .init(key: "P3", address: i1Blocks[1], label: "the table", kind: .block)],
            walks: stacks)
    }

    @Test("6. after every block was heard, the voice's question holds a restart offer")
    func walkEndHoldsRestartOffer() async throws {
        let answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(.control, confidence: 0.9),
                                 controlKind: .init(.resume, confidence: 0.9), target: .init("P1", confidence: 0.9))
        let router = DecideWiringTests.JevRouter([answers])
        let rig = await DecideWiringTests.rig(
            sender: Self.sender("You have heard every part of it. Want me to start again from the top?"),
            router: router, board: Self.heardWalkBoard(), typed: true)
        _ = await DecideWiringTests.turn("continue", rig)
        #expect(await rig.llm.heldOfferForTests?.kind == .restartWalk(root: Self.walkRoot))
    }

    @Test("6. a yes to the restart offer walks the island from its first block, playing on its own")
    func yesRestartsTheWalk() {
        var board = Self.heardWalkBoard()
        board.pendingOffer = Decide.Offer(asked: "Want me to start again from the top?",
                                          kind: .restartWalk(root: Self.walkRoot))
        let turn = Decide.Turn(id: UUID(), text: "yes", by: .localPerson, source: .speech, anchors: [], at: Date())
        let answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(.answerToOffer, confidence: 0.9),
                                 acceptsPendingOffer: 0.95)
        let plan = Decide.plan(.turn(turn, answers, moment: .final, previous: nil), board, .shipped,
                               channels: .shipped)
        #expect(plan.intent == .offerReply(.accept))
        #expect(plan.actions == [.show(Self.i1Blocks[0])])
        #expect(plan.walk?.autoplay == true)
        #expect(plan.voiceBudget == .walk)
    }

    // MARK: - 8. A repeated sentence keeps its cue

    @Test("8. a sentence that repeats keeps its cue marker, so the view still moves")
    func repeatKeepsCue() {
        var replyGuard = ReplyProcessor.ReplyGuard()
        _ = replyGuard.pass("⟨hl:a⟩ It shows the flow. ")
        let second = replyGuard.pass("⟨hl:b⟩ It shows the flow. ")
        #expect(second.contains("⟨hl:b⟩"), "second: \(second)")
        #expect(!second.contains("It shows the flow"))
    }

    // MARK: - 9. The plan lines agree

    static let islandBoard = DecideRulesTests.islandBoard

    @Test("9. an island turn's lines never say the answer is on screen, and say once when it appears")
    func islandLinesAgree() {
        let plan = DecideRulesTests.plan("explain caching", DecideRulesTests.answers(place: .island))
        let prompt = ReplyProcessor.voicePrompt(plan, ran: plan.actions, board: .empty, canRecall: false)
        #expect(!prompt.contains("already on screen"), "\(prompt)")
        #expect(prompt.components(separatedBy: "in a few seconds").count - 1 == 1, "\(prompt)")
        #expect(!prompt.contains("say nothing about what is being shown"), "\(prompt)")
    }

    @Test("9. a short answer shown on the board has one question rule")
    func shownAnswerHasOneQuestionRule() {
        var answers = DecideRulesTests.answers()
        answers.thingOnBoard = .init("P3", confidence: 0.9)
        // The overview island has a figure here, so its Flow block is shown.
        var board = Self.islandBoard
        board.visualSurfaces = ["I1"]
        let plan = DecideRulesTests.plan("what does the flow look like", answers, board: board)
        #expect(plan.voiceBudget == .gistAndNudge)
        let prompt = ReplyProcessor.voicePrompt(plan, ran: plan.actions, board: board, canRecall: false)
        let rules = prompt.split(separator: "\n").filter { $0.lowercased().contains("question") }
        #expect(rules.count == 1, "\(rules)")
    }

    // MARK: - 10. English rules are fallbacks only

    @Test("10. Jev answered that nothing on the board answers it: no word match moves the view")
    func noBoardMatchWhenJevSaysNone() {
        var answers = DecideRulesTests.answers()
        answers.thingOnBoard = .init(JevAnswers.noneKey, confidence: 0.9)
        let plan = DecideRulesTests.plan("explain the cache box", answers, board: Self.islandBoard)
        #expect(!plan.actions.contains { if case .show = $0 { true } else { false } }, "\(plan.actions)")
    }

    @Test("10. the word match is a fallback: it never beats Jev's collaborate answer")
    func collaborateBeatsWordMatch() {
        let plan = DecideRulesTests.plan("explain the cache box", DecideRulesTests.answers(collaborate: 0.9),
                                         board: Self.islandBoard)
        #expect(plan.pieces.contains { $0.id.hasPrefix("sketch:") }, "\(plan.pieces.map(\.id))")
    }

    @Test("10. a bare acknowledgement Jev reads as a request is answered as Jev reads it")
    func bareReplyIsAFallback() {
        let plan = DecideRulesTests.plan("yeah that works", DecideRulesTests.answers(place: .island))
        #expect(plan.pieces.contains { if case .island = $0.content { true } else { false } })
    }

    @Test("10. a no to the voice's question is acknowledged by the voice, not a fixed English line")
    func declineIsTheVoicesLine() {
        var board = Self.islandBoard
        board.pendingOffer = Decide.Offer(asked: "Want to look at the flow?", kind: .look(DecideRulesTests.flow))
        let withJev = DecideRulesTests.plan("no", DecideRulesTests.answers(kind: .answerToOffer, accepts: 0.05),
                                            board: board)
        let withoutJev = DecideRulesTests.plan("no", nil, board: board)
        for plan in [withJev, withoutJev] {
            #expect(plan.intent == .offerReply(.decline))
            #expect(plan.pieces.map(\.content) == [.voice])
            #expect(plan.voiceBudget == .oneAcknowledgingLine)
        }
    }
}
