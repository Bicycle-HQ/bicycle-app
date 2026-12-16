import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Decide

@Suite("Decide types: Jev answers, walks, plans, channels")
struct DecideTypesTests {

    // MARK: - JevAnswers

    static var fullAnswers: [String: Any] { [
        "request_intelligible": ["noul": 0.93],
        "turn_kind": ["choice": "control", "confidence": 0.88],
        "control_kind": ["choice": "continue", "confidence": 0.8],
        "walk_root": ["choice": "W1", "confidence": 0.7],
        "goto_step": ["choice": "I1#s2", "confidence": 0.5],
        "open_task": ["choice": "T2", "confidence": 0.9],
        "which_task": ["choice": "K1", "confidence": 0.8],
        "task_action": ["choice": "refine", "confidence": 0.75],
        "task_specified": ["noul": 0.81],
        "needs_work": ["noul": 0.55],
        "target": ["choice": "P3", "confidence": 0.66],
        "thing_on_board": ["choice": "P4", "confidence": 0.72],
        "named_place": ["choice": "island", "confidence": 0.9],
        "edit_mode": ["choice": "dictate", "confidence": 0.95],
        "collaborate_on_board": ["noul": 0.2],
        "answer_size": ["type": "score", "score": 3, "confidence": 0.6],
        "answer_shape": ["choice": "process", "confidence": 0.7],
        "accepts_pending_offer": ["noul": 0.1],
        "context_coverage": ["choice": "partial", "confidence": 0.4],
        "needs_board_memory": ["noul": 0.65],
        "explicit_background_action": ["noul": 0.3],
        "names_part": ["noul": 0.85],
        "which_part": ["choice": "P3#flow", "confidence": 0.8],
        "wants_walk": ["noul": 0.9],
        "walk_subject": ["choice": "P3", "confidence": 0.7],
        "one_reading": ["score": 2.0, "confidence": 0.6],
        "subject_on_board": ["noul": 0.5],
        "document_kind": ["choice": "brief", "confidence": 0.9],
        "offer_choice": ["choice": "b-ctx", "confidence": 0.7],
        "block_shape": ["choice": "list", "confidence": 0.8],
        "request_finished": ["noul": 0.9],
        "detailed_brief": ["noul": 0.3],
        "skill": ["choice": "code-change", "confidence": 0.8],
        // Keys added since this fixture was written (explain-way questions, Learn, agent runs, web browsing, packs).
        "purpose": ["choice": "follow_process", "confidence": 0.7],
        "named_format": ["choice": "diagram", "confidence": 0.7],
        "explanation_need": ["score": 2.0, "confidence": 0.6],
        "exact_values": ["noul": 0.4],
        "answer_in_context": ["noul": 0.6],
        "answer_source": ["choice": "context", "confidence": 0.7],
        "needs_images": ["noul": 0.2],
        "changes_project": ["noul": 0.3],
        "acts_on_things": ["noul": 0.6],
        "state_changes": ["noul": 0.6],
        "branches": ["noul": 0.4],
        "actors_exchange": ["noul": 0.3],
        "time_order": ["noul": 0.7],
        "causal_chain": ["noul": 0.5],
        "compares": ["noul": 0.2],
        "implement": ["noul": 0.1],
        "newcomer": ["noul": 0.6],
        "you_can_change_it": ["noul": 0.4],
        "on_data_structure": ["noul": 0.8],
        "continues_subject": ["choice": "same", "confidence": 0.8],
        "drawing_speech": ["choice": "asks_canvas_question", "confidence": 0.7],
        "reviews_pull_request": ["noul": 0.9],
        "explanation_feedback": ["noul": 0.3],
        "agent_run_move": ["choice": "go", "confidence": 0.7],
        "answers_question": ["choice": "Q1", "confidence": 0.7],
        "takes_recommendation": ["noul": 0.6],
        "wants_website": ["noul": 0.2],
        "url_known": ["noul": 0.5],
        "best_route": ["choice": "open_page", "confidence": 0.6],
        "pack_layer": ["choice": "definition", "confidence": 0.7],
    ] }

    @Test("a full answers object decodes into every field")
    func decodesFull() throws {
        let data = try JSONSerialization.data(withJSONObject: Self.fullAnswers)
        let answers = JevAnswers(json: data)
        #expect(answers.requestIntelligible == 0.93)
        #expect(answers.turnKind == .init(.control, confidence: 0.88))
        #expect(answers.controlKind == .init(.resume, confidence: 0.8))
        #expect(answers.walkRoot == .init("W1", confidence: 0.7))
        #expect(answers.gotoStep == .init("I1#s2", confidence: 0.5))
        #expect(answers.openTask == .init("T2", confidence: 0.9))
        #expect(answers.taskAction == .init(.refine, confidence: 0.75))
        #expect(answers.taskSpecified == 0.81)
        #expect(answers.needsWork == 0.55)
        #expect(answers.target == .init("P3", confidence: 0.66))
        #expect(answers.thingOnBoard == .init("P4", confidence: 0.72))
        // "none" is kept for thing_on_board: it tells the decider not to fall back to matching words.
        #expect(JevAnswers(answers: ["thing_on_board": ["choice": "none", "confidence": 0.8]]).thingOnBoard
                == .init(JevAnswers.noneKey, confidence: 0.8))
        #expect(answers.namedPlace == .init(.island, confidence: 0.9))
        #expect(answers.editMode == .init(.dictate, confidence: 0.95))
        #expect(answers.collaborateOnBoard == 0.2)
        #expect(answers.answerSize == .init(score: 3, confidence: 0.6))
        #expect(answers.answerShape == .init(.process, confidence: 0.7))
        #expect(answers.acceptsPendingOffer == 0.1)
        #expect(answers.contextCoverage == .init(.partial, confidence: 0.4))
        #expect(answers.needsBoardMemory == 0.65)
        #expect(answers.explicitBackgroundAction == 0.3)
    }

    @Test("a sparse answers object leaves the rest unanswered")
    func decodesSparse() {
        let answers = JevAnswers(answers: [
            "turn_kind": ["choice": "do_work", "confidence": 0.9],
            "needs_work": ["noul": 0.72],
        ])
        var expected = JevAnswers()
        expected.turnKind = .init(.doWork, confidence: 0.9)
        expected.needsWork = 0.72
        #expect(answers == expected)
        #expect(JevAnswers(answers: [:]) == JevAnswers())
    }

    @Test("unknown or malformed values degrade to unanswered, and none means no reference")
    func unknownValuesDegrade() {
        let answers = JevAnswers(answers: [
            "turn_kind": ["choice": "dance", "confidence": 0.9],
            "control_kind": ["noul": 0.4],
            "request_intelligible": ["noul": "high"],
            "open_task": ["choice": "none", "confidence": 0.9],
            "target": ["choice": "none", "confidence": 0.8],
            "walk_root": ["choice": "none", "confidence": 0.8],
            "goto_step": ["score": -3, "confidence": 0.5],
            "answer_size": ["choice": "big"],
            "task_action": "refine",
            "needs_work": ["noul": true],
        ])
        #expect(answers.turnKind == nil)
        #expect(answers.controlKind == nil)
        #expect(answers.requestIntelligible == nil)
        #expect(answers.openTask == nil)
        #expect(answers.target == nil)
        #expect(answers.walkRoot == nil)
        #expect(answers.gotoStep == nil)
        #expect(answers.answerSize == nil)
        #expect(answers.taskAction == nil)
        #expect(answers.needsWork == nil)
        #expect(JevAnswers(json: Data("not json".utf8)) == JevAnswers())
    }

    @Test("every key decodes into a field, and every field has a key")
    func everyKeyHasAField() {
        // `targetRunnerUp` and `probabilities` come from answer probabilities; `targetNone` is a `target` of none.
        #expect(Mirror(reflecting: JevAnswers()).children
            .filter { $0.label != "targetRunnerUp" && $0.label != "probabilities" && $0.label != "targetNone" }.count
            == JevAnswers.Key.allCases.count)
        for key in JevAnswers.Key.allCases {
            guard let answer = Self.fullAnswers[key.rawValue] else {
                Issue.record("no sample answer for \(key.rawValue)")
                continue
            }
            #expect(JevAnswers(answers: [key.rawValue: answer]) != JevAnswers(), "\(key.rawValue)")
        }
    }

    @Test("answer_size is Jev's 0-based level; the threshold reads it from 1")
    func answerSizeScale() {
        let t = Decide.Thresholds.shipped
        // Two levels' worth: 0-based 1.4 is level 2.4, below 2.5.
        #expect(JevAnswers.Score(score: 1.4, confidence: 1).level == 2.4)
        #expect(t.isLargeAnswer(.init(score: 1.4, confidence: 1)) == false)
        #expect(t.isLargeAnswer(.init(score: 1.5, confidence: 1)))
    }

    // MARK: - Questions

    static let fullContext: JevAnswers.QuestionContext = {
        var context = JevAnswers.QuestionContext(
        hasPendingOffer: true,
        openTasks: [.init(key: "T1", label: "review PR 43")],
        places: [.init(key: "P1", label: "the overview island")],
        walks: [.init(key: "I1", label: "the findings of PR 43")],
        walkSteps: [.init(key: "I1#s0", label: "the guard"), .init(key: "I1#s1", label: "the cache")],
        caretActive: true,
        asksBoardMemory: true,
        afterRecall: true,
        partOptions: [.init(key: "P1#flow", label: "diagram: one turn")])
        context.islands = [.init(key: "P1", label: "the overview island")]
        context.documentKinds = [.init(key: "brief", label: "a brief")]
        context.pendingChoices = [.init(key: "b-ctx", label: "Context")]
        context.mayBeWork = true
        context.presentationSkills = [.init(key: "general", label: "any answer"),
                                      .init(key: "code-change", label: "explains a code change")]
        // Conditional questions: packs, PR review, agent runs, drawing, feedback and web browsing
        // each need their context.
        context.heldPack = "learn"
        context.packLayers = [.init(key: "definition", label: "the definition")]
        context.pullRequest = "PR 43"
        context.drawingPeriod = true
        context.explanationOnBoard = true
        context.agentRunPreparing = true
        context.agentRunQuestions = [.init(key: "Q1", label: "Which branch?")]
        context.browsesWeb = true
        return context
    }()

    @Test("the question sets together ask every field, each well formed")
    func questionsCoverEveryField() {
        let final = JevAnswers.questions(for: Self.fullContext)
        let early = JevAnswers.earlyQuestions.merging(JevAnswers.explainQuestions, uniquingKeysWith: { a, _ in a })
        let asked = Set(final.keys).union(early.keys)
        #expect(asked == Set(JevAnswers.Key.allCases.map(\.rawValue)))
        #expect(final[JevAnswers.Key.needsBoardMemory.rawValue] != nil)
        for (key, value) in final.merging(early, uniquingKeysWith: { a, _ in a }) {
            let question = value as? [String: Any]
            let type = question?["type"] as? String
            #expect(["noul", "choice", "score"].contains(type ?? ""), "\(key)")
            let instructions = (question?["instructions"] as? String) ?? ""
            #expect(!instructions.isEmpty, "\(key)")
            #expect(question?["criteria"] != nil, "\(key)")
        }
        // The board's own options are what the reference questions list.
        let openTask = final["open_task"] as? [String: Any]
        #expect((openTask?["criteria"] as? [String: String])?["T1"] == "review PR 43")
        let steps = (final["goto_step"] as? [String: Any])?["criteria"] as? [String: String]
        #expect(steps?["I1#s1"] == "Step 2: the cache")
        #expect(steps?["none"] != nil)
    }

    static func criteria(_ questions: [String: Any], _ key: String) -> [String: String] {
        ((questions[key] as? [String: Any])?["criteria"] as? [String: String]) ?? [:]
    }

    @Test("questions and options with nothing to be read against are not asked")
    func conditionalQuestions() {
        let bare = JevAnswers.questions(for: .init())
        for key in ["accepts_pending_offer", "open_task", "task_action", "target", "walk_root",
                    "goto_step", "edit_mode", "explicit_background_action",
                    "document_kind", "offer_choice"] {
            #expect(bare[key] == nil, "\(key)")
        }
        for key in ["request_intelligible", "turn_kind", "control_kind", "needs_work", "task_specified",
                    "named_place", "collaborate_on_board", "answer_size", "answer_shape", "context_coverage",
                    "needs_board_memory"] {
            #expect(bare[key] != nil, "\(key)")
        }
        // answer_to_offer only with an offer, edit only with a caret.
        #expect(Set(Self.criteria(bare, "turn_kind").keys) == ["respond", "control", "do_work", "show", "noise", "document"])
        #expect(Self.criteria(JevAnswers.questions(for: Self.fullContext), "turn_kind")["answer_to_offer"] != nil)
        #expect(Self.criteria(JevAnswers.questions(for: Self.fullContext), "turn_kind")["edit"] != nil)

        let pause = JevAnswers.pauseQuestions(for: Self.fullContext)
        #expect(pause["request_intelligible"] == nil)
        #expect(pause["needs_board_memory"] != nil)
        #expect(Set(JevAnswers.postAnswerQuestions.keys) == ["context_coverage", "answer_in_context", "needs_work"])
    }

    @Test("after a recall the explicit-work question and the recall coverage wording are asked")
    func postRecallPass() {
        let recall = JevAnswers.questions(for: .init(afterRecall: true))
        #expect(recall["explicit_background_action"] != nil)
        let wording = (recall["context_coverage"] as? [String: Any])?["instructions"] as? String
        #expect(wording?.hasPrefix("After recall") == true)
        let plain = (JevAnswers.questions(for: .init())["context_coverage"] as? [String: Any])?["instructions"] as? String
        #expect(plain?.hasPrefix("After recall") == false)
    }

    @Test("options built from the board resolve back to the same places, tasks, walks and steps")
    func optionsRoundTrip() {
        let task = UUID()
        let findings = Self.walk("I1", 3, label: "the findings")
        var walks = WalkStacks()
        walks.push(findings, for: .localPerson)
        walks.push(Self.walk("D2", 2), for: .person("guest"))
        let diagram = Address(surface: "I2", part: "flow")
        let board = Decide.BoardState(
            places: [.init(key: "I2", address: Address(surface: "I2"), label: "Overview", kind: .island),
                     .init(key: "P1", address: diagram, label: "the diagram", kind: .block),
                     .init(key: "P2", address: Address(surface: "I1", part: "s1"), label: "the cache", kind: .block)],
            openTasks: [.init(id: task, key: "T1", brief: "review PR 43")],
            walks: walks,
            caret: Address(surface: "I7", part: "body"),
            pendingOffer: .init(asked: "Want me to send an agent?", brief: "check the cache"))
        let context = JevAnswers.QuestionContext(board: board, person: .localPerson)
        #expect(context.hasPendingOffer)
        #expect(context.caretActive)
        // Step 1 offers surfaces only, described by what they hold.
        #expect(context.places.map(\.label) == ["Overview. Holds: the diagram."])
        for option in context.places { #expect(board.place(key: option.key) != nil) }
        #expect(board.place(key: "P1")?.address == diagram)
        #expect(context.openTasks == [.init(key: "T1", label: "review PR 43")])
        #expect(board.openTask(key: "T1")?.id == task)
        // Only this person's walks, keyed by root.
        #expect(context.walks == [.init(key: "I1", label: "the findings")])
        #expect(board.walk(key: "I1", for: .localPerson)?.root == Address(surface: "I1"))
        #expect(board.walk(key: "D2", for: .localPerson) == nil)
        // Steps of the last shown walk, labelled from the board's places.
        #expect(context.walkSteps.map(\.key) == ["I1#s0", "I1#s1", "I1#s2"])
        #expect(context.walkSteps[1].label == "the cache")
        for (index, option) in context.walkSteps.enumerated() {
            #expect(board.step(key: option.key, for: .localPerson) == index)
        }
        // A decoded answer key resolves through the same board.
        let answers = JevAnswers(answers: ["goto_step": ["choice": "I1#s2", "confidence": 0.8],
                                           "walk_root": ["choice": "I1", "confidence": 0.8]])
        #expect(answers.gotoStep.flatMap { board.step(key: $0.value, for: .localPerson) } == 2)
        #expect(answers.walkRoot.flatMap { board.walk(key: $0.value, for: .localPerson) }?.label == "the findings")
    }

    // MARK: - Walks

    static func walk(_ root: String, _ count: Int, label: String? = nil) -> Walk {
        Walk(root: Address(surface: root), steps: (0..<count).map { Address(surface: root, part: "s\($0)") },
             label: label)
    }

    @Test("next, back and goto stay inside the walk")
    func walkBounds() {
        var walk = Self.walk("I1", 3)
        #expect(walk.current == nil)
        let ok1 = walk.back() == false
        #expect(ok1)
        let ok2 = walk.next()
        #expect(ok2)
        #expect(walk.current == Address(surface: "I1", part: "s0"))
        let ok3 = walk.back() == false
        #expect(ok3)
        let ok4 = walk.next()
        #expect(ok4)
        let ok5 = walk.next()
        #expect(ok5)
        #expect(walk.isAtEnd)
        let ok6 = walk.next() == false
        #expect(ok6)
        #expect(walk.cursor == 2)
        let ok7 = walk.back()
        #expect(ok7)
        #expect(walk.cursor == 1)
        let ok8 = walk.goto(3) == false
        #expect(ok8)
        let ok9 = walk.goto(-1) == false
        #expect(ok9)
        #expect(walk.cursor == 1)
        let ok10 = walk.goto(0)
        #expect(ok10)
        #expect(walk.cursor == 0)
    }

    @Test("a barge-in pauses at the last step heard in full, and continue resumes there")
    func pauseAtLastFullyPlayed() {
        var walk = Self.walk("W", 5)
        walk.autoplay = true
        walk.goto(2)
        // Narration of steps 2, 3, 4 in chunks 0-3; step 3 has chunks 1 and 2.
        walk.pause(atLastFullyPlayed: 1, chunkSteps: [2, 3, 3, 4])
        #expect(walk.isPaused)
        #expect(walk.pausedAt == 2)
        #expect(walk.cursor == 2)
        #expect(walk.autoplay == false)
        walk.resume(autoplay: true)
        #expect(walk.isPaused == false)
        #expect(walk.autoplay)
        let ok11 = walk.next()
        #expect(ok11)
        #expect(walk.cursor == 3)

        // The first chunk was cut: paused before the narration's first step.
        var cut = Self.walk("W", 5)
        cut.goto(1)
        cut.pause(atLastFullyPlayed: nil, chunkSteps: [1, 2])
        #expect(cut.pausedAt == 0)
        #expect(cut.cursor == 0)

        // Cut during step 0: still paused, before the first step, and continue starts at step 0.
        var fromStart = Self.walk("W", 5)
        fromStart.autoplay = true
        fromStart.pause(atLastFullyPlayed: nil, chunkSteps: [0, 1])
        #expect(fromStart.isPaused)
        #expect(fromStart.pausedAt == nil)
        #expect(fromStart.cursor == nil)
        #expect(fromStart.autoplay == false)
        fromStart.resume(autoplay: true)
        let ok12 = fromStart.next()
        #expect(ok12)
        #expect(fromStart.cursor == 0)

        var whole = Self.walk("W", 5)
        whole.pause(atLastFullyPlayed: 3, chunkSteps: [2, 3, 3, 4])
        #expect(whole.pausedAt == 4)
    }

    @Test("each person has their own stack")
    func perPersonStacks() {
        var stacks = WalkStacks()
        let other = Patch.Actor.person("guest")
        stacks.push(Self.walk("A", 3), for: .localPerson)
        stacks.push(Self.walk("B", 3), for: other)
        stacks.next(for: .localPerson)
        stacks.next(for: .localPerson)
        #expect(stacks.top(for: .localPerson)?.cursor == 1)
        #expect(stacks.top(for: other)?.cursor == nil)
        #expect(stacks.top(for: other)?.root == Address(surface: "B"))
        stacks.pop(for: other)
        #expect(stacks.walks(for: other).isEmpty)
        #expect(stacks.walks(for: .localPerson).count == 1)
        #expect(stacks.next(for: other) == .noWalk)
    }

    @Test("a walk pushed over another pops back to the earlier cursor when finished")
    func pushAndPopBack() {
        var stacks = WalkStacks()
        let findings = Address(surface: "I1")
        stacks.push(Self.walk("I1", 4), for: .localPerson)
        let ok13 = stacks.next(for: .localPerson) == .moved(Address(surface: "I1", part: "s0"))
        #expect(ok13)
        let changes = Self.walk("D2", 2)
        stacks.push(changes, for: .localPerson)
        let ok14 = stacks.next(for: .localPerson) == .moved(Address(surface: "D2", part: "s0"))
        #expect(ok14)
        let ok15 = stacks.next(for: .localPerson) == .moved(Address(surface: "D2", part: "s1"))
        #expect(ok15)
        // Past the end of the change walk: it pops and the findings walk is back in view at f1, not moved on.
        let finished = stacks.next(for: .localPerson)
        guard case let .finished(popped, nowShowing) = finished else {
            Issue.record("expected finished, got \(finished)")
            return
        }
        #expect(popped.root == changes.root)
        #expect(nowShowing == Address(surface: "I1", part: "s0"))
        #expect(stacks.walks(for: .localPerson).map(\.root) == [findings])
        #expect(stacks.lastShown(for: .localPerson)?.root == findings)
        // A named root moves that walk, not the top one, and it becomes the last shown walk a bare "next" means.
        stacks.push(Self.walk("D3", 2), for: .localPerson)
        let ok16 = stacks.next(root: findings, for: .localPerson) == .moved(Address(surface: "I1", part: "s1"))
        #expect(ok16)
        #expect(stacks.top(for: .localPerson)?.cursor == nil)
        #expect(stacks.lastShown(for: .localPerson)?.root == findings)
        let ok17 = stacks.next(for: .localPerson) == .moved(Address(surface: "I1", part: "s2"))
        #expect(ok17)
        let ok18 = stacks.goto(3, root: findings, for: .localPerson) == Address(surface: "I1", part: "s3")
        #expect(ok18)
        let ok19 = stacks.back(root: findings, for: .localPerson) == Address(surface: "I1", part: "s2")
        #expect(ok19)
        // Pushing a walk whose root is already stacked replaces it.
        stacks.push(Self.walk("I1", 4), for: .localPerson)
        #expect(stacks.walks(for: .localPerson).map(\.root) == [Address(surface: "D3"), findings])
        #expect(stacks.walk(root: findings, for: .localPerson)?.cursor == nil)
    }

    // MARK: - TurnPlan

    static var samplePlan: Decide.TurnPlan {
        Decide.TurnPlan(
            intent: .work(.init(task: UUID(uuidString: "00000000-0000-0000-0000-0000000000AB"), action: .refine)),
            pieces: [
                .init(id: "voice", channel: "voice", content: .voice),
                .init(id: "p2", channel: "island", content: .island(request: "the findings"),
                      reserved: Address(surface: "I9")),
            ],
            placement: .amend(Address(surface: "I1", part: "b3")),
            voiceBudget: .gistAndNudge,
            source: .pause,
            version: 2,
            actor: .localPerson)
    }

    @Test("the trace line is stable and names every decision")
    func traceLine() {
        let line = Self.samplePlan.traceLine
        #expect(line == "turnplan version=2 source=pause intent=work:00000000-0000-0000-0000-0000000000ab:refine "
                + "placement=amend:I1#b3 budget=gist_and_nudge actor=person:person pieces=voice,island "
                + "actions=none offer=none walk=none grounding=uncovered")
        #expect(line == Self.samplePlan.traceLine)

        var other = Self.samplePlan
        other.intent = .control(.next, root: Address(surface: "I1"))
        other.placement = .newIsland
        other.voiceBudget = .oneAcknowledgingLine
        other.source = .app
        other.pieces = []
        other.actions = [.show(Address(surface: "I2")), .dispatch(.new)]
        other.offer = .init(asked: "Continue from step 3?", kind: .continueWalk(root: Address(surface: "W"), step: 2))
        other.walk = Self.walk("W", 4)
        other.grounding = .covered
        #expect(other.traceLine == "turnplan version=2 source=app intent=control:next:I1 "
                + "placement=new_island budget=one_line actor=person:person pieces=none "
                + "actions=show:I2,dispatch:new:new offer=continue_walk:W:2 walk=W:4 grounding=covered")
        for (intent, token) in [(Decide.Intent.answer, "answer"), (.noise, "noise"),
                                (.offerReply(.decline), "offer:decline"),
                                (.control(.goto(3), root: nil), "control:goto:3"),
                                (.control(.pause, root: nil), "control:pause"),
                                (.control(.next, root: nil), "control:next"), (.work(.new), "work:new:new"),
                                (.edit(Address(surface: "I7", part: "body"), .dictate), "edit:dictate:I7#body"),
                                (.show(Address(surface: "I2")), "show:I2")] {
            var plan = Self.samplePlan
            plan.intent = intent
            #expect(plan.traceLine.contains(" intent=\(token) "), "\(token)")
        }
    }

    @Test("each offer kind says what a yes does")
    func offers() {
        let task = UUID()
        let root = Address(surface: "W")
        #expect(Decide.Offer(asked: "Send an agent?", brief: "check it").onAccept == .work(.new))
        #expect(Decide.Offer(asked: "Send an agent?", brief: "check it").brief == "check it")
        #expect(Decide.Offer(asked: "What should it look into?", kind: .askTask(brief: "an agent")).onAccept == nil)
        #expect(Decide.Offer(asked: "Continue from step 3?", kind: .continueWalk(root: root, step: 2)).onAccept
                == .control(.resume, root: root))
        #expect(Decide.Offer(asked: "Push it?", kind: .consent(task: task)).onAccept
                == .work(.init(task: task, action: .confirm)))
    }

    // MARK: - Plan()

    @Test("plan() is deterministic, numbers revisions, and names its source, actor and grounding")
    func planIsDeterministic() {
        let turn = Decide.Turn(id: UUID(), text: "what does this do?", by: .localPerson,
                               anchors: [Address(surface: "I1", part: "b2")], at: Date(timeIntervalSince1970: 5))
        let input = Decide.DecideInput.turn(turn, JevAnswers(answers: Self.fullAnswers), moment: .pause, previous: nil)
        let board = Decide.BoardState(islandInView: "I1", subjectIsland: "I1")
        let first = Decide.plan(input, board, .shipped, channels: .shipped)
        let second = Decide.plan(input, board, .shipped, channels: .shipped)
        #expect(first == second)
        #expect(first.source == .pause)
        #expect(first.version == 1)
        #expect(first.actor == .localPerson)
        // `context_coverage` partial covers the question (the recall rule).
        #expect(first.grounding == .covered)

        let final = Decide.plan(.turn(turn, JevAnswers(answers: ["context_coverage": ["choice": "complete",
                                                                                     "confidence": 0.9]]),
                                      moment: .final, previous: first),
                                board, .shipped, channels: .shipped)
        #expect(final.version == 2)
        #expect(final.source == .final)
        #expect(final.grounding == .covered)

        let guest = Decide.Turn(id: UUID(), text: "next", by: .person("guest"), source: .click)
        let noAnswers = Decide.plan(.turn(guest, nil, moment: .pause, previous: nil), .empty, .shipped,
                                    channels: .shipped)
        #expect(noAnswers.actor == .person("guest"))
        #expect(noAnswers.source == .app)
        #expect(guest.typed == false)
        let event = Decide.plan(.event(.alert("CI failed", .waitForPause)), .empty, .shipped, channels: .shipped)
        #expect(event.source == .event)
    }

    @Test("the shipped thresholds are today's cuts, and refine/cancel/stop keep their own bars")
    func shippedThresholds() {
        let t = Decide.Thresholds.shipped
        #expect(Decide.Thresholds(JevThresholds.shipped, unsureBand: .answer) == t)
        #expect(t.needsWorkOffer == 0.40)
        #expect(t.needsWork == 0.70)
        #expect(t.caretWaitCap == 1.6)
        #expect(t.taskActionCut(.refine) == 0.6)
        #expect(t.taskActionCut(.cancel) == 0.5)
        #expect(t.taskActionCut(.stop) == 0.5)
        #expect(t.taskActionCut(.confirm) == t.choiceConfidenceFloor)
        // A dev-mode change to a per-action cut reaches plan.
        var tuned = JevThresholds.shipped
        tuned.continuesRunningTask = 0.8
        tuned.explicitBackgroundAction = 0.7
        #expect(Decide.Thresholds(tuned, unsureBand: .answer).continuesRunningTask == 0.8)
        #expect(Decide.Thresholds(tuned, unsureBand: .answer).explicitBackgroundAction == 0.7)
    }

    // MARK: - Channels

    struct TestChannel: Decide.Channel {
        let id = "test-map"
        let capabilities: Decide.ChannelCapabilities = [.spatial, .interactive]
    }

    @Test("the registry picks the tightest channel with every needed capability")
    func registryPicks() {
        let shipped = Decide.ChannelRegistry.shipped
        #expect(shipped.best(for: [])?.id == "voice")
        #expect(shipped.best(for: [.spatial])?.id == "whiteboard")
        #expect(shipped.best(for: [.stepwise, .spatial])?.id == "whiteboard")
        #expect(shipped.best(for: [.exact])?.id == "island")
        #expect(shipped.best(for: [.spatial, .exact]) == nil)
    }

    @Test("a channel registered in a test is picked without touching Decide")
    func testChannelIsPicked() {
        var registry = Decide.ChannelRegistry.shipped
        #expect(registry.best(for: [.spatial, .interactive]) == nil)
        registry.register(TestChannel())
        #expect(registry.best(for: [.spatial, .interactive])?.id == "test-map")
        #expect(registry.best(for: [.spatial])?.id == "whiteboard")
        #expect(registry.channel(id: "test-map") != nil)
    }
}
