import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Decide

/// B1: the rules of `Decide.plan`, without audio.
@Suite("Decide rules: answers and board to a plan")
struct DecideRulesTests {

    typealias Plan = Decide.TurnPlan
    typealias Board = Decide.BoardState
    typealias Place = Decide.BoardState.Place
    typealias Choice = JevAnswers.Choice

    // MARK: - Fixtures

    /// Fixed so reserved addresses are stable: they start "12345678".
    static let turnID = UUID(uuidString: "12345678-0000-0000-0000-000000000000")!
    static let reserved = "12345678"

    static func at(_ surface: String, _ part: String? = nil) -> Address { Address(surface: surface, part: part) }

    static func answers(kind: JevAnswers.TurnKind? = .respond, kindConfidence: Double = 0.9,
                        intelligible: Double? = 0.95, control: JevAnswers.ControlKind? = nil,
                        controlConfidence: Double = 0.9, walkRoot: String? = nil, gotoStep: String? = nil, openTask: String? = nil,
                        taskAction: JevAnswers.TaskAction? = nil, taskActionConfidence: Double = 0.9,
                        taskSpecified: Double? = nil, needsWork: Double? = nil, target: String? = nil,
                        place: JevAnswers.NamedPlace? = nil, placeConfidence: Double = 0.9,
                        editMode: JevAnswers.EditMode? = nil, collaborate: Double? = nil, size: Double? = nil,
                        shape: JevAnswers.AnswerShape? = nil, accepts: Double? = nil,
                        coverage: JevAnswers.Coverage? = .complete, explicit: Double? = nil) -> JevAnswers {
        JevAnswers(requestIntelligible: intelligible,
                   turnKind: kind.map { Choice($0, confidence: kindConfidence) },
                   controlKind: control.map { Choice($0, confidence: controlConfidence) },
                   walkRoot: walkRoot.map { Choice($0, confidence: 0.9) },
                   gotoStep: gotoStep.map { Choice($0, confidence: 0.9) },
                   openTask: openTask.map { Choice($0, confidence: 0.9) },
                   taskAction: taskAction.map { Choice($0, confidence: taskActionConfidence) },
                   taskSpecified: taskSpecified, needsWork: needsWork,
                   target: target.map { Choice($0, confidence: 0.9) },
                   namedPlace: place.map { Choice($0, confidence: placeConfidence) },
                   editMode: editMode.map { Choice($0, confidence: 0.9) },
                   collaborateOnBoard: collaborate,
                   answerSize: size.map { JevAnswers.Score(score: $0, confidence: 0.9) },
                   answerShape: shape.map { Choice($0, confidence: 0.9) },
                   acceptsPendingOffer: accepts,
                   contextCoverage: coverage.map { Choice($0, confidence: 0.9) },
                   explicitBackgroundAction: explicit)
    }

    static func plan(_ text: String, _ answers: JevAnswers?, board: Board = .empty, t: Decide.Thresholds = .shipped,
                     channels: Decide.ChannelRegistry = .shipped, anchors: [Address] = [],
                     by person: Patch.Actor = .localPerson, source: Decide.TurnSource = .speech,
                     moment: Decide.PlanSource = .final, previous: Plan? = nil) -> Plan {
        let turn = Decide.Turn(id: turnID, text: text, by: person, source: source, anchors: anchors,
                               at: Date(timeIntervalSince1970: 1))
        return Decide.plan(.turn(turn, answers, moment: moment, previous: previous), board, t, channels: channels)
    }

    static let overview = at("I1")
    static let outline = at("I1", "outline")
    static let flow = at("I1", "flow")
    static let table = at("I1", "table")
    static let box = at("W1", "box1")

    static let islandBoard = Board(
        islandInView: "I1", subjectIsland: "I1", subjectBlocks: [outline, flow, table],
        places: [
            Place(key: "P1", address: overview, label: "the overview", kind: .island, takesAnswer: true),
            Place(key: "P2", address: outline, label: "the outline", kind: .block),
            Place(key: "P3", address: flow, label: "the diagram you had drawn", kind: .block),
            Place(key: "P4", address: table, label: "that table", kind: .block),
            Place(key: "P5", address: box, label: "the cache box", kind: .whiteboardElement),
        ])

    static let t2 = UUID(uuidString: "00000000-0000-0000-0000-0000000000a2")!
    static let t6 = UUID(uuidString: "00000000-0000-0000-0000-0000000000a6")!

    static func walkBoard(_ walks: [(Patch.Actor, Walk)], places: [Place] = []) -> Board {
        var stacks = WalkStacks()
        for (person, walk) in walks { stacks.push(walk, for: person) }
        return Board(places: places, walks: stacks)
    }

    // MARK: - Ten-case paper test (all three passes)

    struct Row: CustomTestStringConvertible, Sendable {
        var name: String
        var text: String
        var answers: JevAnswers?
        var board: Board = .empty
        var anchors: [Address] = []
        var source: Decide.TurnSource = .speech
        var intent: Decide.Intent
        var placement: Decide.Placement = .none
        var budget: Decide.VoiceBudget
        var actions: [Decide.Action] = []
        var channels: [String]
        var testDescription: String { name }
    }

    static let findings = at("F1")
    static let findingBlocks = (1...4).map { at("F1", "f\($0)") }
    static let findingsBoard = Board(
        islandInView: "F1", subjectIsland: "F1", subjectBlocks: findingBlocks,
        places: [Place(key: "P1", address: findings, label: "PR 43 findings", kind: .island, takesAnswer: true)]
            + findingBlocks.enumerated().map { Place(key: "F\($0.offset + 1)", address: $0.element,
                                                     label: "finding \($0.offset + 1)", kind: .block) },
        openTasks: [.init(id: t2, key: "T2", brief: "fix the image guard", anchors: [at("F1", "f1")])])

    static let i7Body = at("I7", "body")
    static let emailBoard = Board(islandInView: "I7", subjectIsland: "I7",
                                  places: [Place(key: "P1", address: at("I7"), label: "the email", kind: .island, takesAnswer: true),
                                           Place(key: "P2", address: i7Body, label: "the body", kind: .block),
                                           Place(key: "P3", address: at("I7", "p2"), label: "second paragraph",
                                                 kind: .block)])

    static let filterBoard = Board(
        islandInView: "I6",
        places: [Place(key: "P1", address: at("I6", "filter"), label: "region filter", kind: .control)],
        openTasks: [.init(id: t6, key: "T6", brief: "Q3 sales by region",
                          anchors: [at("I6"), at("I6", "filter"), at("I6", "chart")])])

    static let tenCases: [Row] = [
        // PR review and supervising the fixer.
        Row(name: "1. what did you find is a spoken answer",
            text: "What did you find?", answers: answers(size: 1), board: findingsBoard,
            intent: .answer, budget: .full, channels: ["voice"]),
        Row(name: "1. yes after the outline starts a walk over the findings",
            text: "Yes.", answers: answers(kind: .control, control: .next), board: findingsBoard,
            intent: .control(.next, root: findings), budget: .short, actions: [.show(findingBlocks[0])],
            channels: ["voice"]),
        // A new engineer learns a codebase.
        Row(name: "2. how a turn travels is a process: whiteboard, steps and a walk",
            text: "How does a turn get from the mic to the speaker in this repo?",
            answers: answers(size: 3, shape: .process),
            intent: .answer, budget: .oneAcknowledgingLine, actions: [.draw(at("sketch-12345678", "p-12345678"))],
            channels: ["voice", "whiteboard", "whiteboard"]),
        Row(name: "2. a question anchored to a block is answered on its island",
            text: "Where is the end of turn decided?", answers: answers(size: 0),
            board: islandBoard, anchors: [outline],
            intent: .answer, placement: .amend(outline), budget: .oneAcknowledgingLine, actions: [.amend(outline)],
            channels: ["voice", "island"]),
        Row(name: "2. walk me through it walks the island in view (Jev: continue, the island)",
            text: "Walk me through it.", answers: answers(kind: .control, control: .resume, target: "P1"),
            board: islandBoard,
            intent: .control(.next, root: overview), budget: .walk, actions: [.show(outline)],
            channels: ["voice"]),
        Row(name: "4. yes to the open task confirms it, never a new run",
            text: "Yes.", answers: answers(kind: .doWork, openTask: "T2", taskAction: .confirm),
            board: findingsBoard,
            intent: .work(.init(task: t2, action: .confirm)), budget: .none,
            actions: [.send(.init(task: t2, action: .confirm))], channels: []),
        // Sketch on the whiteboard together.
        Row(name: "5. what if the cache sits here draws by the element pointed at",
            text: "What if the cache sits here?", answers: answers(size: 1), board: islandBoard, anchors: [box],
            intent: .answer, budget: .gistAndNudge, actions: [.draw(at("W1", "w-12345678"))],
            channels: ["voice", "whiteboard"]),
        // The analyst's filter click.
        Row(name: "6. a filter click refines the live task with no answers yet",
            text: "filter region = EMEA", answers: nil, board: filterBoard, anchors: [at("I6", "filter")],
            source: .click,
            intent: .work(.init(task: t6, action: .refine)), budget: .none,
            actions: [.send(.init(task: t6, action: .refine))], channels: []),
        Row(name: "6. the click rule is final: a later respond answer cannot unsend it",
            text: "filter region = EMEA", answers: answers(size: 3), board: filterBoard,
            anchors: [at("I6", "filter")], source: .click,
            intent: .work(.init(task: t6, action: .refine)), budget: .none,
            actions: [.send(.init(task: t6, action: .refine))], channels: []),
        // Co-write a cold email.
        Row(name: "7. help me write an email makes a new island",
            text: "Help me write a cold email to a CFO about Canvas.", answers: answers(place: .island, size: 2),
            intent: .answer, placement: .newIsland, budget: .gistAndNudge,
            actions: [.openIsland(at("answer-12345678"))], channels: ["voice", "island"]),
        Row(name: "7. three subject lines goes to the subject island",
            text: "Give me three subject lines.", answers: answers(size: 2, shape: .list), board: emailBoard,
            intent: .answer, placement: .amend(at("I7")), budget: .oneAcknowledgingLine, actions: [.amend(at("I7"))],
            channels: ["voice", "island"]),
        // A student, step by step.
        Row(name: "10. teach me gradient descent is a process on the whiteboard",
            text: "Teach me how gradient descent works.", answers: answers(size: 3, shape: .process),
            board: islandBoard,
            intent: .answer, budget: .oneAcknowledgingLine, actions: [.draw(at("W1", "p-12345678"))],
            channels: ["voice", "whiteboard", "whiteboard"]),
    ]

    @Test("each ten-case turn gives its plan", arguments: tenCases)
    func tenCase(_ row: Row) {
        let plan = Self.plan(row.text, row.answers, board: row.board, anchors: row.anchors, source: row.source)
        #expect(plan.intent == row.intent)
        #expect(plan.placement == row.placement)
        #expect(plan.voiceBudget == row.budget)
        #expect(plan.actions == row.actions)
        #expect(plan.pieces.map(\.channel) == row.channels)
        // Determinism: the same input twice gives the same plan.
        #expect(plan == Self.plan(row.text, row.answers, board: row.board, anchors: row.anchors, source: row.source))
    }

    @Test("1. a change walk pushed over the findings walk: next names its walk, a bare next means the last shown")
    func walkStackNext() {
        var findingsWalk = Walk(root: Self.findings, steps: Self.findingBlocks, label: "PR 43 findings")
        findingsWalk.next()
        let changes = Self.at("D1")
        let changeSteps = [Self.at("D1", "c1"), Self.at("D1", "c2")]
        let board = Self.walkBoard([(.localPerson, findingsWalk),
                                    (.localPerson, Walk(root: changes, steps: changeSteps))])
        let named = Self.plan("Next bug.", Self.answers(kind: .control, control: .next, walkRoot: "F1"), board: board)
        #expect(named.intent == .control(.next, root: Self.findings))
        #expect(named.actions == [.show(Self.findingBlocks[1])])
        let bare = Self.plan("Next.", Self.answers(kind: .control, control: .next), board: board)
        #expect(bare.intent == .control(.next, root: changes))
        #expect(bare.actions == [.show(changeSteps[0])])
    }

    @Test("2. the process walk reserves its steps; animate plays it on its own")
    func processWalk() {
        let plan = Self.plan("How does a turn get from the mic to the speaker in this repo?",
                             Self.answers(size: 3, shape: .process))
        let root = Self.at("sketch-12345678", "p-12345678")
        #expect(plan.walk?.root == root)
        #expect(plan.walk?.steps == (1...5).map { Self.at("sketch-12345678", "p-12345678-s\($0)") })
        #expect(plan.walk?.autoplay == true, "hand run v7: a process walk always plays on its own")
        #expect(plan.pieces[1].reserved == root)
        #expect(plan.pieces[2].content == .steps((1...5).map { "sketch-12345678#p-12345678-s\($0)" }))
        #expect(plan.placement == .none)
        let animated = Self.plan("Animate how BFS works.", Self.answers(size: 3, shape: .process))
        #expect(animated.walk?.autoplay == true)
    }

    @Test("2. walk me through it (Jev: continue, the island) pushes a walk over its blocks, autoplaying")
    func walkThroughIsland() {
        let plan = Self.plan("Walk me through it.", Self.answers(kind: .control, control: .resume, target: "P1"),
                             board: Self.islandBoard)
        #expect(plan.walk?.root == Self.overview)
        #expect(plan.walk?.steps == [Self.outline, Self.flow, Self.table])
        #expect(plan.walk?.autoplay == true)
        #expect(plan.placement == .none)
    }

    @Test("8. each person's next moves only their own walk")
    func perPersonWalks() {
        let a = Patch.Actor.person("A"), b = Patch.Actor.person("B")
        let board = Self.walkBoard([(a, Walk(root: Self.at("IA"), steps: [Self.at("IA", "1"), Self.at("IA", "2")])),
                                    (b, Walk(root: Self.at("IB"), steps: [Self.at("IB", "1")]))])
        let next = Self.answers(kind: .control, control: .next)
        let forA = Self.plan("next", next, board: board, by: a)
        #expect(forA.intent == .control(.next, root: Self.at("IA")))
        #expect(forA.actions == [.show(Self.at("IA", "1"))])
        #expect(forA.actor == a)
        let forB = Self.plan("next", next, board: board, by: b)
        #expect(forB.intent == .control(.next, root: Self.at("IB")))
        #expect(forB.actor == b)
    }

    @Test("10. a click on the step control moves that walk, with no answers")
    func stepClick() {
        let root = Self.at("W1", "p-1")
        let steps = [Self.at("W1", "p-1-s1"), Self.at("W1", "p-1-s2")]
        let board = Self.walkBoard([(.localPerson, Walk(root: root, steps: steps))],
                                   places: [Place(key: "P9", address: Self.at("W1", "step"), label: "step",
                                                  kind: .control)])
        let plan = Self.plan("step", nil, board: board, anchors: [Self.at("W1", "step")], source: .click)
        #expect(plan.intent == .control(.next, root: root))
        #expect(plan.actions == [.show(steps[0])])
    }

    @Test("9. and 1. events: a report or an alert is a notice at its urgency, a change says nothing")
    func events() {
        let report = Decide.Report(task: Self.t2, notice: "PR 43 reviewed: four issues, one blocking.",
                                   requestedBy: .person("B"))
        let plan = Decide.plan(.event(.report(report, .waitForPause)), .empty, .shipped, channels: .shipped)
        #expect(plan.intent == .answer)
        #expect(plan.source == .event)
        #expect(plan.actor == .person("B"))
        #expect(plan.placement == .none)
        #expect(plan.pieces == [.init(id: "notice", channel: "voice",
                                      content: .line("PR 43 reviewed: four issues, one blocking."),
                                      urgency: .waitForPause)])
        let alert = Decide.plan(.event(.alert("CI failed on develop, three tests.", .interrupt)), .empty,
                                .shipped, channels: .shipped)
        #expect(alert.pieces.map(\.urgency) == [.interrupt])
        #expect(alert.pieces.map(\.content) == [.line("CI failed on develop, three tests.")])
        let change = Decide.plan(.event(.change(Self.flow, by: .agent("T2"), .restyled, .showOnly)), .empty, .shipped,
                                 channels: .shipped)
        #expect(change.intent == .noise)
        #expect(change.pieces.isEmpty)
    }

    // MARK: - The 4 Oct hand-run turns

    @Test("a show with nothing to resolve claims no move")
    func showUnresolved() {
        let plan = Self.plan("show me the diagram", Self.answers(kind: .show), board: .empty)
        #expect(plan.intent == .answer)
        #expect(plan.actions.isEmpty)
        #expect(plan.placement == .none)
    }

    @Test("covered answers and bare acknowledgements do not start backend work")
    func coveredOrBareDoesNotDispatch() {
        for text in ["Yes", "Thanks"] {
            let plan = Self.plan(text, Self.answers(taskSpecified: 0.9, needsWork: 0.9, coverage: .insufficient))
            #expect(!plan.actions.contains { if case .dispatch = $0 { true } else { false } })
        }
        let covered = Self.plan("Explain the onboarding", Self.answers(taskSpecified: 0.9, needsWork: 0.9))
        #expect(!covered.actions.contains { if case .dispatch = $0 { true } else { false } })
    }

    @Test("make a new island comparing X and Y opens a new island, not the subject")
    func newIslandComparing() {
        let plan = Self.plan("make a new island comparing X and Y",
                             Self.answers(place: .island, size: 3, shape: .comparison), board: Self.islandBoard)
        #expect(plan.placement == .newIsland)
        #expect(plan.actions == [.openIsland(Self.at("answer-12345678"))])
        #expect(plan.pieces.map(\.channel) == ["voice", "island"])
        #expect(plan.pieces[1].reserved == Self.at("answer-12345678"))
        #expect(plan.voiceBudget == .gistAndNudge)
    }

    @Test("how does BFS work goes to the whiteboard with a stepwise piece and a walk")
    func bfs() {
        let plan = Self.plan("how does BFS work", Self.answers(size: 3, shape: .process))
        #expect(plan.pieces.map(\.content) == [
            .voice, .whiteboard(request: "how does BFS work"),
            .steps((1...5).map { "sketch-12345678#p-12345678-s\($0)" }),
        ])
        #expect(plan.walk != nil)
        #expect(plan.placement == .none)
    }

    // MARK: - No answers yet

    @Test("no answers: the voice-only default, full budget")
    func defaultVoiceOnly() {
        let plan = Self.plan("what does this do?", nil, board: Self.islandBoard, moment: .pause)
        #expect(plan.intent == .answer)
        #expect(plan.source == .app)
        #expect(plan.voiceBudget == .full)
        #expect(plan.pieces.map(\.content) == [.voice])
        #expect(plan.actions.isEmpty)
    }

    // MARK: - Offers, work and the unsure band (legacy path parity)

    static let sendOffer = Decide.Offer(asked: Decide.Line.sendAgentOffer, brief: "find the image changes")

    @Test("a yes to the held offer sends it, whatever else the turn scored")
    func offerYes() {
        let board = Board(pendingOffer: Self.sendOffer)
        for kind: JevAnswers.TurnKind in [.answerToOffer, .respond] {
            let plan = Self.plan("Yes, do it.", Self.answers(kind: kind, needsWork: 0.37, accepts: 0.8), board: board)
            #expect(plan.intent == .offerReply(.accept))
            #expect(plan.actions == [.dispatch(.init(task: nil, action: .new, brief: """
                find the image changes

                The person then said, when asked whether to send an agent: Yes, do it.
                """))])
            #expect(plan.pieces.map(\.content) == [.line("Okay, I’ll prepare the brief.")])
        }
    }

    @Test("a no drops the offer; between the cuts the turn is answered and the offer stays")
    func offerNoAndUnsure() {
        let board = Board(pendingOffer: Self.sendOffer)
        let no = Self.plan("No thanks.", Self.answers(kind: .answerToOffer, accepts: 0.1), board: board)
        #expect(no.intent == .offerReply(.decline))
        #expect(no.pieces.map(\.content) == [.line("Okay, I won't send it.")])
        #expect(no.actions.isEmpty)
        let between = Self.plan("Hmm, maybe.", Self.answers(kind: .answerToOffer, accepts: 0.35), board: board)
        #expect(between.intent == .answer)
        #expect(between.actions.isEmpty)
    }

    @Test("answer_to_offer with no offer held, or no offer answer, is answered")
    func offerReplyWithoutOffer() {
        #expect(Self.plan("Yes.", Self.answers(kind: .answerToOffer, accepts: 0.9)).intent == .answer)
        #expect(Self.plan("Yes.", Self.answers(kind: .answerToOffer), board: Board(pendingOffer: Self.sendOffer))
                .intent == .answer)
    }

    @Test("a yes to continue from step N resumes the paused walk after the last step heard")
    func continueWalkOffer() {
        var walk = Walk(root: Self.overview, steps: [Self.outline, Self.flow, Self.table], autoplay: true)
        walk.next()
        walk.next()
        walk.pause(atLastFullyPlayed: 0, chunkSteps: [1, 1])
        var board = Self.walkBoard([(.localPerson, walk)])
        board.pendingOffer = Decide.Offer(asked: "Continue from step 1?",
                                          kind: .continueWalk(root: Self.overview, step: 0))
        let plan = Self.plan("Yes.", Self.answers(kind: .answerToOffer, accepts: 0.9), board: board)
        #expect(plan.intent == .offerReply(.accept))
        #expect(plan.actions == [.show(Self.flow)])
    }

    /// The unsure band is for do_work turns only.
    static let overviewTurn = "Hi. Can you help me get a ten thousand feet overview of the system?"
    static func overviewAnswers(kind: JevAnswers.TurnKind = .respond) -> JevAnswers {
        answers(kind: kind, kindConfidence: kind == .respond ? 0.97 : 0.9, taskSpecified: 0.71, needsWork: 0.47,
                coverage: .insufficient)
    }

    @Test("a respond turn in the needs_work band is answered whatever the unsure band", arguments: [
        UnsureBandChoice.send, .answer,
    ])
    func respondTurnIgnoresUnsureBand(_ band: UnsureBandChoice) {
        var t = Decide.Thresholds.shipped
        t.unsureBand = band
        let plan = Self.plan(Self.overviewTurn, Self.overviewAnswers(), t: t)
        #expect(plan.intent == .answer)
        #expect(plan.actions.isEmpty)
        #expect(plan.offer == nil)
        #expect(plan.grounding == .uncovered)
    }

    // MARK: - a sure stop ends the running task

    /// "Stop the agent." with control_kind stop@1.0 and the open task named, while Jev gave the turn
    /// do_work@0.42 or respond@0.64.
    static func sureStop(kind: JevAnswers.TurnKind, kindConfidence: Double, stop: Double) -> JevAnswers {
        answers(kind: kind, kindConfidence: kindConfidence, control: .stop, controlConfidence: stop,
                openTask: "T2", taskAction: .stop, taskActionConfidence: 0.86, needsWork: 0.55)
    }

    static let running = Board(openTasks: [.init(id: t2, key: "T2", brief: "fix the guard")])

    @Test("a sure stop with a task running stops it, whatever kind Jev gave the turn", arguments: [
        (JevAnswers.TurnKind.doWork, 0.42), (.respond, 0.64), (.respond, 0.44),
    ])
    func sureStopEndsRunningTask(kind: JevAnswers.TurnKind, confidence: Double) {
        let plan = Self.plan("Stop the agent.", Self.sureStop(kind: kind, kindConfidence: confidence, stop: 1.0),
                             board: Self.running)
        #expect(plan.actions == [.stopSpeaking, .send(.init(task: Self.t2, action: .stop))])
        #expect(Decide.Thresholds.shipped.controlStopCut == 0.8)
        #expect(JevThresholds.shipped.controlStop == 0.8)
    }

    @Test("a stop below the cut does not stop the running task")
    func unsureStopLeavesTask() {
        let plan = Self.plan("Stop the agent.", Self.sureStop(kind: .respond, kindConfidence: 0.64, stop: 0.6),
                             board: Self.running)
        #expect(!plan.actions.contains(.send(.init(task: Self.t2, action: .stop))))
    }

    @Test("a sure stop with no task running plans as it did before")
    func sureStopWithNothingRunning() {
        let sure = Self.plan("Stop the agent.", Self.sureStop(kind: .respond, kindConfidence: 0.64, stop: 1.0))
        var noControl = Self.sureStop(kind: .respond, kindConfidence: 0.64, stop: 1.0)
        noControl.controlKind = nil
        let before = Self.plan("Stop the agent.", noControl)
        #expect(sure.intent == before.intent)
        #expect(sure.actions == before.actions)
    }

    // MARK: - a show turn never goes to a running task

    static let t79 = UUID(uuidString: "79c71a3b-0000-0000-0000-000000000000")!
    static let portfolio = at("answer-fe30053a")
    static let searchIsland = at("working-b8a20bfa")

    /// A Codex lookup on breadth first search running, with its working island, beside the portfolio answer island.
    static let searchRunning = Board(
        places: [
            Place(key: "answer-fe30053a", address: portfolio, label: "the portfolio", kind: .island, takesAnswer: true),
            Place(key: "working-b8a20bfa", address: searchIsland, label: "breadth first search", kind: .island, takesAnswer: true),
        ],
        openTasks: [.init(id: t79, key: "task-79c71a3b", brief: "breadth first search", anchors: [searchIsland])])

    static func sendsRefine(_ plan: Plan) -> Bool {
        plan.actions.contains { if case let .send(ref) = $0 { ref.action == .refine } else { false } }
    }

    @Test("a refine whose target is another island is not sent to the running task")
    func refineOfAnotherIslandIsNotSent() {
        var read = Self.answers(kind: .respond, taskAction: .refine, taskActionConfidence: 0.81)
        read.target = Choice("answer-fe30053a", confidence: 1.0)
        let plan = Self.plan("Add the mutual funds to it.", read, board: Self.searchRunning)
        #expect(!Self.sendsRefine(plan))
    }

    // MARK: - Rulings

    @Test("do_work with a low needs_work is an answer: draw the onboarding flow goes on the whiteboard")
    func lowNeedsWorkDraws() {
        let plan = Self.plan("draw the onboarding flow on the whiteboard",
                             Self.answers(kind: .doWork, kindConfidence: 0.97, taskAction: .new, needsWork: 0.10,
                                          place: .whiteboard))
        #expect(plan.intent == .answer)
        #expect(plan.pieces.map(\.channel) == ["voice", "whiteboard"])
        #expect(plan.actions == [.draw(Self.at("sketch-12345678", "w-12345678"))])
    }

    // MARK: - "Can you show it visually?"

    @Test("a question that names a visualization still counts as a look, not a request for something new")
    func visualizationQuestionIsNotNew() {
        // "What does the latency visualization mean?": Jev names no new place.
        #expect(!Decide.asksForNew(Self.answers(place: .island), t: .shipped))
        // "Can you show it visually?": Jev names the whiteboard.
        #expect(Decide.asksForNew(Self.answers(place: .whiteboard), t: .shipped))
    }

    @Test("a picture asked for in words is drawn when Jev's reading is split below every cut")
    func pictureWordsDrawOnSplitReading() {
        let split = Self.answers(kind: .doWork, kindConfidence: 0.33, taskSpecified: 0.83, needsWork: 0.21,
                                 place: .none, placeConfidence: 0.33, collaborate: 0.36, size: 1.46,
                                 shape: .prose, coverage: .partial)
        let plan = Self.plan("Can you show it visually?", split)
        #expect(plan.intent == .answer)
        #expect(plan.pieces.map(\.channel).contains("whiteboard"), "\(plan.pieces.map(\.channel))")
        #expect(plan.actions.contains { if case .draw = $0 { true } else { false } }, "\(plan.actions)")
    }

    @Test("a question that only names a diagram is answered, not drawn")
    func diagramQuestionIsAnswered() {
        let plan = Self.plan("What is a sequence diagram?", Self.answers(kind: .respond, size: 0))
        #expect(plan.pieces.map(\.channel) == ["voice"])
    }

    @Test("make a new island comparing X and Y: do_work with low needs_work and a selection opens a new island")
    func newIslandWithSelection() {
        let plan = Self.plan("make a new island comparing X and Y",
                             Self.answers(kind: .doWork, kindConfidence: 0.63, taskAction: .new, needsWork: 0.15,
                                          target: JevAnswers.newIslandKey, place: .island, size: 3),
                             board: Self.islandBoard, anchors: [Self.flow])
        #expect(plan.intent == .answer)
        #expect(plan.placement == .newIsland)
        #expect(plan.actions == [.openIsland(Self.at("answer-12345678"))])
    }

    @Test("a place named by words only, small answer: the voice answers and the view moves; nothing is written")
    func wordTargetDoesNotWrite() {
        let plan = Self.plan("what does the diagram mean?", Self.answers(target: "P3", size: 1),
                             board: Self.islandBoard)
        #expect(plan.intent == .answer)
        #expect(plan.placement == .none)
        #expect(plan.actions == [.show(Self.flow)])
        let large = Self.plan("explain every edge of the diagram", Self.answers(target: "P3", size: 3),
                              board: Self.islandBoard)
        #expect(large.placement == .amend(Self.flow))
    }

    @Test("walk me through a new subject is answered, not a walk over the island in view")
    func walkThroughNewSubject() {
        let plan = Self.plan("walk me through how payments work", Self.answers(size: 1, shape: .prose),
                             board: Self.islandBoard)
        #expect(plan.walk == nil)
        #expect(plan.intent == .answer)
        #expect(plan.placement == .none)
        let process = Self.plan("walk me through how payments work", Self.answers(size: 3, shape: .process),
                                board: Self.islandBoard)
        #expect(process.walk?.autoplay == true)
        #expect(process.walk?.root == Self.at("W1", "p-12345678"))
    }

    @Test("a clicked control acts by its own kind; a click on a step goes to it")
    func clickedControls() {
        var walk = Self.tour
        walk.next()
        walk.next()
        let places = [Place(key: "B", address: Self.at("I1", "back"), label: "back", kind: .control, control: .back),
                      Place(key: "R", address: Self.at("I1", "restart"), label: "start over", kind: .control,
                            control: .goto(0))]
        let board = Self.walkBoard([(.localPerson, walk)], places: places)
        let back = Self.plan("back", nil, board: board, anchors: [Self.at("I1", "back")], source: .click)
        #expect(back.intent == .control(.back, root: Self.overview))
        #expect(back.actions == [.show(Self.outline)])
        let restart = Self.plan("start over", nil, board: board, anchors: [Self.at("I1", "restart")], source: .click)
        #expect(restart.intent == .control(.goto(0), root: Self.overview))
        let step = Self.plan("outline", nil, board: board, anchors: [Self.outline], source: .click)
        #expect(step.intent == .control(.goto(0), root: Self.overview))
    }

    @Test("a click on a part of a task's island is a refine only when the task wrote that part")
    func ownershipIsExact() {
        let board = Board(places: [Place(key: "P1", address: Self.at("I6", "notes"), label: "notes", kind: .block)],
                          openTasks: [.init(id: Self.t6, key: "T6", brief: "sales", anchors: [Self.at("I6")])])
        let plan = Self.plan("notes", nil, board: board, anchors: [Self.at("I6", "notes")], source: .click)
        #expect(plan.actions.isEmpty)
    }

    @Test("the answer that states the held task sends the held request with it")
    func heldTaskCompleted() {
        let board = Board(pendingOffer: .init(asked: Decide.Line.askTask,
                                              kind: .askTask(brief: "Can you dispatch a survey agent")))
        let plan = Self.plan("find how Jev works", Self.answers(kind: .doWork, taskAction: .new, taskSpecified: 0.9,
                                                                needsWork: 0.9), board: board)
        #expect(plan.actions == [.dispatch(.init(task: nil, action: .new, brief: """
            Can you dispatch a survey agent

            The person then said what it should do: find how Jev works
            """, taskSpecified: 0.9))])
    }

    @Test("the unsure band setting reaches the thresholds from the dev cuts")
    func bandFromSettings() {
        #expect(Decide.Thresholds(JevThresholds.shipped, unsureBand: .send).unsureBand == .send)
    }

    @Test("unintelligible words are read back and nothing is sent, whatever the kind")
    func unintelligible() {
        let plan = Self.plan("council d crowd tax and the weather tomorrow",
                             Self.answers(kind: .doWork, intelligible: 0.2, taskSpecified: 0.9, needsWork: 0.9))
        #expect(plan.actions.isEmpty)
        #expect(plan.pieces.map(\.content) == [.line(
            "I heard “council d crowd tax and the weather tomorrow” and couldn’t make sense of it. Can you say that again?")])
    }

    // MARK: - Controls

    static let tour = Walk(root: Self.overview, steps: [Self.outline, Self.flow, Self.table])

    @Test("control kinds: stop says stopped, pause holds, back and goto and start over move the cursor")
    func controls() {
        var walk = Self.tour
        walk.next()
        walk.next()
        let board = Self.walkBoard([(.localPerson, walk)])
        let stop = Self.plan("stop", Self.answers(kind: .control, control: .stop), board: board)
        #expect(stop.intent == .control(.stop, root: nil))
        #expect(stop.pieces.map(\.content) == [.line("Stopped.")])
        let pause = Self.plan("hold on", Self.answers(kind: .control, control: .pause), board: board)
        #expect(pause.intent == .control(.pause, root: Self.overview))
        #expect(pause.pieces.isEmpty)
        let back = Self.plan("go back", Self.answers(kind: .control, control: .back), board: board)
        #expect(back.intent == .control(.back, root: Self.overview))
        #expect(back.actions == [.show(Self.outline)])
        let goto = Self.plan("go to the table", Self.answers(kind: .control, control: .goto, gotoStep: "I1#table"),
                             board: board)
        #expect(goto.intent == .control(.goto(2), root: Self.overview))
        #expect(goto.actions == [.show(Self.table)])
        let over = Self.plan("start over", Self.answers(kind: .control, control: .startOver), board: board)
        #expect(over.intent == .control(.goto(0), root: Self.overview))
        // A low-confidence control is answered.
        #expect(Self.plan("next", Self.answers(kind: .control, kindConfidence: 0.3, control: .next), board: board)
                .intent == .answer)
    }

    @Test("a control anchored to a walk's island moves that walk, not the last shown one")
    func anchoredControl() {
        let other = Walk(root: Self.at("I9"), steps: [Self.at("I9", "a")])
        let board = Self.walkBoard([(.localPerson, Self.tour), (.localPerson, other)])
        let plan = Self.plan("next", Self.answers(kind: .control, control: .next), board: board,
                             anchors: [Self.flow])
        #expect(plan.intent == .control(.next, root: Self.overview))
    }

    // MARK: - Placement (turn program parity)

    struct PlaceRow: CustomTestStringConvertible, Sendable {
        let name: String
        let answers: JevAnswers
        var anchors: [Address] = []
        let placement: Decide.Placement
        let channels: [String]
        var testDescription: String { name }
    }

    // `size` is the wire score, 0-based: 0.0 is level 1, 2.0 is level 3.
    static let placeRows: [PlaceRow] = [
        PlaceRow(name: "named island wins over size", answers: answers(place: .island, size: 0),
                 placement: .newIsland, channels: ["voice", "island"]),
        PlaceRow(name: "named whiteboard wins over collaborate and size",
                 answers: answers(place: .whiteboard, collaborate: 0.9, size: 4),
                 placement: .none, channels: ["voice", "whiteboard"]),
        PlaceRow(name: "a low-confidence named place falls to none",
                 answers: answers(place: .island, placeConfidence: 0.2, collaborate: 0.1, size: 0),
                 placement: .none, channels: ["voice"]),
        PlaceRow(name: "collaborate at the cut starts a sketch", answers: answers(collaborate: 0.6, size: 4),
                 placement: .none, channels: ["voice", "whiteboard"]),
        PlaceRow(name: "collaborate below the cut goes on to size", answers: answers(collaborate: 0.59, size: 0),
                 placement: .none, channels: ["voice"]),
        PlaceRow(name: "size 1 is voice only", answers: answers(size: 0), placement: .none, channels: ["voice"]),
        PlaceRow(name: "size 2 is voice only", answers: answers(size: 1), placement: .none, channels: ["voice"]),
        PlaceRow(name: "size 3 is an island", answers: answers(size: 2), placement: .newIsland,
                 channels: ["voice", "island"]),
        PlaceRow(name: "a split 2.4 leans voice only", answers: answers(size: 1.4), placement: .none,
                 channels: ["voice"]),
        PlaceRow(name: "an unanswered size is voice only", answers: answers(size: nil), placement: .none,
                 channels: ["voice"]),
        PlaceRow(name: "an unanswered kind falls to respond", answers: answers(kind: nil, size: 2),
                 placement: .newIsland, channels: ["voice", "island"]),
        PlaceRow(name: "an anchored turn amends its island whatever its size", answers: answers(size: 0),
                 anchors: [at("I8", "imageEdge")], placement: .amend(at("I8", "imageEdge")),
                 channels: ["voice", "island"]),
        PlaceRow(name: "an anchored turn that would have been a sketch still goes to its island",
                 answers: answers(collaborate: 0.9), anchors: [at("I8", "imageEdge")],
                 placement: .amend(at("I8", "imageEdge")), channels: ["voice", "island"]),
        PlaceRow(name: "naming the whiteboard wins over the anchor", answers: answers(place: .whiteboard),
                 anchors: [at("I8", "imageEdge")], placement: .none, channels: ["voice", "whiteboard"]),
        PlaceRow(name: "naming an island keeps the anchored one", answers: answers(place: .island),
                 anchors: [at("I8", "imageEdge")], placement: .amend(at("I8", "imageEdge")),
                 channels: ["voice", "island"]),
    ]

    @Test("placement follows the turn program's order", arguments: placeRows)
    func placement(_ row: PlaceRow) {
        let plan = Self.plan("explain the retry flow", row.answers, anchors: row.anchors)
        #expect(plan.placement == row.placement)
        #expect(plan.pieces.map(\.channel) == row.channels)
        #expect(plan.voiceBudget == (row.channels.count > 1 ? .gistAndNudge : .full))
    }

    @Test("the anchor does not change control or noise")
    func anchorLeavesOtherKinds() {
        let anchors = [Self.at("I8", "imageEdge")]
        let noise = Self.plan("mm", Self.answers(kind: .noise), anchors: anchors)
        #expect(noise.intent == .noise)
        #expect(noise.pieces.isEmpty)
        #expect(noise.voiceBudget == .none)
    }

    @Test("a follow-up with no target goes to the subject island")
    func followUpAmendsSubject() {
        let plan = Self.plan("and the error cases?", Self.answers(size: 3), board: Self.islandBoard)
        #expect(plan.placement == .amend(Self.overview))
        #expect(plan.actions == [.amend(Self.overview)])
    }

    @Test("tuned cut-offs move the branches")
    func tunedCuts() {
        var tuned = Decide.Thresholds.shipped
        tuned.collaborateOnBoard = 0.4
        tuned.answerSizeIslandFrom = 3.5
        tuned.choiceConfidenceFloor = 0.2
        tuned.acceptsPendingOffer = 0.9
        #expect(Self.plan("x", Self.answers(collaborate: 0.45), t: tuned).pieces.map(\.channel) == ["voice", "whiteboard"])
        #expect(Self.plan("x", Self.answers(size: 2), t: tuned).placement == .none)
        #expect(Self.plan("Yes", Self.answers(kind: .answerToOffer, accepts: 0.8),
                          board: Board(pendingOffer: Self.sendOffer), t: tuned).intent == .answer)
    }

    // MARK: - Grounding

    @Test("uncovered: the voice points at the finished agent answer; covered: no pointer")
    func grounding() {
        let board = Board(finishedAnswer: Self.at("R1"))
        let uncovered = Self.plan("explain them file by file", Self.answers(size: 1, coverage: .insufficient),
                                  board: board)
        #expect(uncovered.grounding == .uncovered)
        #expect(uncovered.pieces.first?.target == Self.at("R1"))
        let unanswered = Self.plan("explain them file by file", Self.answers(size: 1, coverage: nil), board: board)
        #expect(unanswered.grounding == .uncovered)
        let covered = Self.plan("explain them file by file", Self.answers(size: 1, coverage: .complete), board: board)
        #expect(covered.grounding == .covered)
        #expect(covered.pieces.first?.target == nil)
    }

    // MARK: - Channels

    struct DocChannel: Decide.Channel {
        let id = "test-doc"
        let capabilities: Decide.ChannelCapabilities = [.exact]
    }

    @Test("a channel registered in the test is picked by capability, with no edit to Decide")
    func testChannelPicked() {
        var registry = Decide.ChannelRegistry.shipped
        registry.register(DocChannel())
        let plan = Self.plan("compare the three retry strategies", Self.answers(size: 3), channels: registry)
        #expect(plan.pieces.map(\.channel) == ["voice", "test-doc"])
        #expect(plan.placement == .newIsland)
    }

    // MARK: - Honest actions

    @Test("the plan lists every action it runs; a spoken-only answer lists none")
    func honestActions() {
        #expect(Self.plan("what is it", Self.answers(size: 0)).actions.isEmpty)
        #expect(Self.plan("what is it", nil).actions.isEmpty)
        for row in Self.tenCases {
            let plan = Self.plan(row.text, row.answers, board: row.board, anchors: row.anchors, source: row.source)
            // Every new island or drawing piece has its action.
            for piece in plan.pieces {
                switch piece.content {
                case .island where piece.reserved != nil:
                    #expect(plan.actions.contains(.openIsland(piece.reserved!)), "\(row.name)")
                case .whiteboard:
                    #expect(plan.actions.contains(.draw(piece.reserved!)), "\(row.name)")
                default: break
                }
            }
        }
    }
}
