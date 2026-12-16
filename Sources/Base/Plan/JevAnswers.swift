import Foundation

// The one Jev schema: `JevAnswers` carries every answer `Decide.plan` reads, and `questions(for:)` is the one
// question set that produces it. Values are raw; every cut lives in `Decide.Thresholds`.

/// `nil` is an unanswered question, or an answer whose value this build does not know.
public struct JevAnswers: Sendable, Equatable {
    // One copy-on-write box: at full size, debug builds overflowed a cooperative thread's stack.
    struct _Fields: Sendable, Equatable {
        var requestIntelligible: Double?
        var reviewsPullRequest: Double?
        var explanationFeedback: Double?
        var agentRunMove: Choice<AgentRunMove>?
        var answersQuestion: Choice<String>?
        var takesRecommendation: Double?
        var saysWait: Double?
        var alsoSends: Double?
        var enoughToStart: Score?
        var agentCanStart: Double?
        var brainstormMove: Choice<BrainstormMove>?
        var brainstormPick: Choice<String>?
        var decideMove: Choice<DecideMove>?
        var decidePick: Choice<String>?
        var personAct: Choice<PersonAct>?
        var wantsWebsite: Double?
        var urlKnown: Double?
        var bestRoute: Choice<BestRoute>?
        var skill: Choice<String>?
        var packLayer: Choice<String>?
        var continuesSubject: Choice<String>?
        var turnKind: Choice<TurnKind>?
        var controlKind: Choice<ControlKind>?
        var walkRoot: Choice<String>?
        var gotoStep: Choice<String>?
        var openTask: Choice<String>?
        var taskAction: Choice<TaskAction>?
        var whichTask: Choice<String>?
        var taskSpecified: Double?
        var needsWork: Double?
        var target: Choice<String>?
        var targetRunnerUp: String?
        var targetNone: Double?
        var thingOnBoard: Choice<String>?
        var namedPlace: Choice<NamedPlace>?
        var editMode: Choice<EditMode>?
        var collaborateOnBoard: Double?
        var answerSize: Score?
        var answerShape: Choice<AnswerShape>?
        var acceptsPendingOffer: Double?
        var contextCoverage: Choice<Coverage>?
        var answerInContext: Double?
        var answerSource: Choice<AnswerSource>?
        var drawingSpeech: Choice<DrawingSpeech>?
        var needsBoardMemory: Double?
        var explicitBackgroundAction: Double?
        var namesPart: Double?
        var whichPart: Choice<String>?
        var wantsWalk: Double?
        var walkSubject: Choice<String>?
        var followsUp: Choice<String>?
        var oneReading: Score?
        var subjectOnBoard: Double?
        var documentKind: Choice<String>?
        var offerChoice: Choice<String>?
        var blockShape: Choice<BlockShape>?
        var requestFinished: Double?
        var detailedBrief: Double?
        var purpose: Choice<Purpose>?
        var namedFormat: Choice<NamedFormat>?
        var explanationNeed: Score?
        var exactValues: Double?
        var needsImages: Double?
        var changesProject: Double?
        var fidelity: Double?
        var whichAction: Choice<String>?
        var alsoBackgroundWork: Double?
        var removesImage: Double?
        var whatIfCase: Choice<String>?
        var sourceQuestion: Choice<String>?
        var refersToDrawing: Double?
        var actsOnThings: Double?
        var stateChanges: Double?
        var branches: Double?
        var actorsExchange: Double?
        var timeOrder: Double?
        var causalChain: Double?
        var compares: Double?
        var implement: Double?
        var newcomer: Double?
        var youCanChangeIt: Double?
        var onDataStructure: Double?
        var structureOnly: Double?
        var handsOff: Double?
        var namedStates: Double?
        var tablesAndRelations: Double?
        var dataPath: Double?
        var fixedStages: Double?
        var planVersusBuilt: Double?
        var measuredNumbers: Double?
        var probabilities: [String: [String: Double]] = [:]
    }
    final class _Box: @unchecked Sendable, Equatable {
        var fields: _Fields
        init(_ fields: _Fields) { self.fields = fields }
        static func == (lhs: _Box, rhs: _Box) -> Bool { lhs === rhs || lhs.fields == rhs.fields }
    }
    private var _box: _Box
    private mutating func _cow() {
        if !isKnownUniquelyReferenced(&_box) { _box = _Box(_box.fields) }
    }
    public var customMirror: Mirror {
        Mirror(self, children: Mirror(reflecting: _box.fields).children, displayStyle: .struct)
    }

    public struct Choice<Value: Sendable & Equatable>: Sendable, Equatable {
        public var value: Value
        public var confidence: Double

        public init(_ value: Value, confidence: Double) {
            self.value = value
            self.confidence = confidence
        }
    }

    /// `score` is the probability-weighted level index from 0, so it can land between levels;
    /// probabilities are keyed "0", "1", …
    public struct Score: Sendable, Equatable, Codable {
        public var score: Double
        public var confidence: Double

        public init(score: Double, confidence: Double) {
            self.score = score
            self.confidence = confidence
        }

        /// Counted from 1, the scale of the dev page and `Decide.Thresholds.answerSizeIslandFrom`.
        public var level: Double { score + 1 }
    }

    public enum TurnKind: String, Sendable, CaseIterable, Codable {
        /// Speech not meant for the assistant: background, filler, a fragment or its own voice heard back.
        case noise
        /// Moving a walk, or stopping or pausing what Canvas is saying.
        case control
        /// A yes or no to the question Canvas asked (the pending offer).
        case answerToOffer = "answer_to_offer"
        /// Work beyond an answer, including telling an open task to do more, stop or cancel.
        case doWork = "do_work"
        case respond
        /// Words for, or an instruction about, a block being written.
        case edit
        /// Something already on the board.
        case show
        /// Create a document to write together, or start on one on the board.
        case document
        /// Offered only when the turn or recent conversation names a PR.
        case changeMap = "change_map"
    }

    public enum ControlKind: String, Sendable, CaseIterable, Codable {
        case next
        case back
        /// `gotoStep`.
        case goto
        case startOver = "start_over"
        case resume = "continue"
        /// Without ending anything.
        case pause
        /// An agent is stopped by `taskAction`.
        case stop
        case undo
        case doneWriting = "done_writing"
        /// As the island's own button does.
        case maximize
        case restore
        /// What a preview island serves (dev server, mockup, deck, px0).
        case startServer = "start_server"
        case stopServer = "stop_server"
        /// A button shown on an island, such as Retry or Apply comments.
        case pressButton = "press_button"
        /// The slide deck in view, one page filling the canvas.
        case present
        case exitPresent = "exit_present"
        /// Without it Jev picked the closest control on every turn.
        case none
    }

    // Asked only while "Browse websites by voice" is on.
    /// The voice only loads a URL; an agent with browser tools can click and type.
    public enum BestRoute: String, Sendable, CaseIterable, Codable {
        case openPage = "open_page"
        /// Clicks, typing, forms or several steps; an agent with the browser tools does it.
        case operatePage = "operate_page"
        /// No browser needed: a background agent or the usual routing.
        case backgroundWork = "background_work"
    }

    public enum TaskAction: String, Sendable, CaseIterable, Codable {
        case new
        /// A yes to work the task asked about or proposed.
        case confirm
        /// The same work said more precisely, or a correction.
        case refine
        case cancel
        case stop
        // A move to another agent, model or route, not a cancel.
        case reroute
    }

    /// `named_place` asks `new_island` and each island by key; decoding folds them into `island`.
    /// The place layer reads which island from the option probabilities.
    public enum NamedPlace: String, Sendable, CaseIterable, Codable {
        case none
        case whiteboard
        case island
    }

    public enum EditMode: String, Sendable, CaseIterable, Codable {
        case dictate
        case instruct
    }

    // Jev chooses a block's shape after an edit ("our product is about making things visual").
    public enum BlockShape: String, Sendable, CaseIterable, Codable {
        case keep
        case paragraph
        case list
        /// Things done in order, as a numbered list.
        case steps
        case table
    }

    public enum AnswerShape: String, Sendable, CaseIterable, Codable {
        case prose
        case list
        /// States over time: an algorithm, a pipeline, a lifecycle.
        case process
        case comparison
    }

    /// What people asking this want to do with the island; the author is told it.
    public enum Purpose: String, Sendable, CaseIterable, Codable {
        case getOneFact = "get_one_fact"
        case openOrAct = "open_or_act"
        case followProcess = "follow_process"
        case compareSelect = "compare_select"
        case understandConcept = "understand_concept"
        case seeThing = "see_thing"
        case findOnBoard = "find_on_board"
        case changeBoard = "change_board"
    }

    /// Kinds before `table` are main explanation ways, with the raw value of their `Decide.ExplainWay`.
    public enum NamedPicture: String, Sendable, CaseIterable {
        case timeline
        case flowchart
        case sequence
        case swimlane
        case stateMachine = "state_machine"
        case chart
        /// Without it, "explain the DFD level zero" read as `other_picture` and drew a swimlane.
        case dataFlow = "data_flow"
        case schema
        case pipeline
        case table
        case map
        case otherPicture = "other_picture"
        case none
    }

    public enum NamedFormat: String, Sendable, CaseIterable, Codable {
        case chart
        case diagram
        case table
        case preview
        case links
        case none
    }

    /// Without it, a question about the latest changes was answered as if the board held them.
    public enum AnswerSource: String, Sendable, CaseIterable, Codable {
        case model
        /// The conversation, the board, or notes retrieved this turn.
        case context
        /// Project files, git, live or connected data, the web: anything that changes over time.
        case outside
    }

    public enum Coverage: String, Sendable, CaseIterable, Codable {
        case complete
        case partial
        case insufficient
    }

    // Speech while drawing; the first three address Canvas and get a
    // reply now, the others are kept as context.
    public enum DrawingSpeech: String, Sendable, CaseIterable, Codable {
        case asksCanvasQuestion = "asks_canvas_question"
        case asksCanvasOpinion = "asks_canvas_opinion"
        case tellsCanvasToAct = "tells_canvas_to_act"
        case thinkingAloud = "thinking_aloud"
        case namingWhatIsDrawn = "naming_what_is_drawn"
        case talkingToSomeoneElse = "talking_to_someone_else"

        public static let addressesCanvas: [DrawingSpeech] = [.asksCanvasQuestion, .asksCanvasOpinion,
                                                              .tellsCanvasToAct]
    }

    /// One key per stored property, in the same order.
    public enum Key: String, Sendable, CaseIterable {
        case requestIntelligible = "request_intelligible"
        case turnKind = "turn_kind"
        case controlKind = "control_kind"
        case walkRoot = "walk_root"
        case gotoStep = "goto_step"
        case openTask = "open_task"
        /// The `BoardTask` the utterance belongs to, `new` or `none`.
        case whichTask = "which_task"
        case taskAction = "task_action"
        case taskSpecified = "task_specified"
        case needsWork = "needs_work"
        case target = "target"
        case thingOnBoard = "thing_on_board"
        case namedPlace = "named_place"
        case editMode = "edit_mode"
        case collaborateOnBoard = "collaborate_on_board"
        case answerSize = "answer_size"
        case answerShape = "answer_shape"
        case acceptsPendingOffer = "accepts_pending_offer"
        case contextCoverage = "context_coverage"
        case answerInContext = "answer_in_context"
        case answerSource = "answer_source"
        case needsBoardMemory = "needs_board_memory"
        case explicitBackgroundAction = "explicit_background_action"
        case namesPart = "names_part"
        case whichPart = "which_part"
        case wantsWalk = "wants_walk"
        case walkSubject = "walk_subject"
        /// The place the request follows up on, or `new_subject`; read by `Decide.PlaceRanking`.
        case followsUp = "follows_up"
        /// Which island already answers the request, asked in the turn call.
        case sameAnswer = "same_answer"
        case oneReading = "one_reading"
        case subjectOnBoard = "subject_on_board"
        case documentKind = "document_kind"
        case offerChoice = "offer_choice"
        case blockShape = "block_shape"
        case requestFinished = "request_finished"
        case detailedBrief = "detailed_brief"
        case purpose = "purpose"
        case namedFormat = "named_format"
        case explanationNeed = "explanation_need"
        case exactValues = "exact_values"
        /// Asked with the presentation questions.
        case needsImages = "needs_images"
        // Asked with the presentation questions; the lookup run reads it
        // to choose read-only or write.
        case changesProject = "changes_project"
        // Asked with `which_action` when it offers `render_mockup`; read only by that builder.
        case fidelity = "fidelity"
        case whichAction = "which_action"
        /// Asked with `which_action`: a second request for background work beside the one Bicycle answers now.
        case alsoBackgroundWork = "also_background_work"
        /// Asked while a document on screen holds an image.
        case removesImage = "removes_image"
        /// Asked while the skill island holds an example with stored what-if alternatives.
        case whatIfCase = "what_if_case"
        /// Asked while a source is held.
        case sourceQuestion = "source_question"
        /// Asked while the whiteboard holds a drawing.
        case refersToDrawing = "refers_to_drawing"
        /// Asked only during a drawing period.
        case drawingSpeech = "drawing_speech"
        /// Asked only when a pull request is in play.
        case reviewsPullRequest = "reviews_pull_request"
        /// Asked only while a presentation skill island is on the board.
        case explanationFeedback = "explanation_feedback"
        /// Browser questions, asked only while "Browse websites by voice" is on.
        case wantsWebsite = "wants_website"
        case urlKnown = "url_known"
        case bestRoute = "best_route"
        /// Over the registry index (`QuestionContext.presentationSkills`).
        case skill = "skill"
        /// Which way into the held pack subject (`QuestionContext.packLayers`).
        case packLayer = "pack_layer"
        /// Whether the newest request is about the held example, whatever its skill.
        case continuesSubject = "continues_subject"
        // Explanation-way questions, asked in their own call on an answer turn (`explainQuestions`).
        case actsOnThings = "acts_on_things"
        case stateChanges = "state_changes"
        case branches = "branches"
        case actorsExchange = "actors_exchange"
        case timeOrder = "time_order"
        case causalChain = "causal_chain"
        case compares = "compares"
        case implement = "implement"
        case newcomer = "newcomer"
        case youCanChangeIt = "you_can_change_it"
        case onDataStructure = "on_data_structure"
        case structureOnly = "structure_only"
        case handsOff = "hands_off"
        case namedStates = "named_states"
        case tablesAndRelations = "tables_and_relations"
        case dataPath = "data_path"
        case fixedStages = "fixed_stages"
        case planVersusBuilt = "plan_versus_built"
        case measuredNumbers = "measured_numbers"
        /// An explain-way question; its probabilities are kept.
        case namedPicture = "named_picture"
        /// Asked only while an agent run is being prepared (`QuestionContext.agentRunQuestions`).
        case agentRunMove = "agent_run_move"
        case answersQuestion = "answers_question"
        case takesRecommendation = "takes_recommendation"
        /// Asked while an agent run or brainstorm is live.
        case saysWait = "says_wait"
        // Asked with the loop's move question; read only by the loop's answer handler.
        case alsoSends = "also_sends"
        // Asked once enough loop questions are answered; read by
        // `DecideRules+Loop.loopSendOffer` by level probability.
        case enoughToStart = "enough_to_start"
        // Asked on a possible work turn with no loop prepared; routes
        // between Brainstorm and the agent run.
        case agentCanStart = "agent_can_start"
        /// Asked only while a brainstorm is live (`QuestionContext.brainstormPreparing`).
        case brainstormMove = "brainstorm_move"
        case brainstormPick = "brainstorm_pick"
        /// Asked only while a decision is live (`QuestionContext.decisionPreparing`).
        case decideMove = "decide_move"
        case decidePick = "decide_pick"
        /// Asked on every turn; only `act` starts a skill step.
        case personAct = "person_act"
    }

    public enum PersonAct: String, Sendable, Equatable, CaseIterable, Codable {
        case act, ask, inform, answer
    }

    public enum DecideMove: String, Sendable, Equatable, CaseIterable, Codable {
        case pick
        case takeRecommendation = "take_recommendation"
        case runOptions = "run_options"
        case changeCriteria = "change_criteria"
        case whatIf = "what_if"
        case evidence
        case forCustomer = "for_customer"
        case deeper
        case handOff = "hand_off"
        case cancel
        case other
    }

    public enum BrainstormMove: String, Sendable, Equatable, CaseIterable, Codable {
        case answer
        /// An explicit approval of the written design doc.
        case approve
        /// Send the brief now, in any phase.
        case send
        // Go on with the recommendations for every open question, as the card's Go does.
        case go
        case park
        /// A side question or idea instead of an answer: answered briefly and parked; the last question is asked again.
        case aside
        /// See something about what is being designed; the loop draws it (`loopShowPlan`).
        case show
        /// "Do you understand?": a one-line confirmation, then the last question again.
        case checkIn = "check_in"
        case adds
        case stressTest = "stress_test"
        case cancel
        case other
    }

    public enum AgentRunMove: String, Sendable, Equatable, CaseIterable, Codable {
        case answer
        /// Send the brief now, in any phase; open questions take Bicycle's picks.
        case go
        /// At Go, the person says back in their own words what the work will do.
        case explainBack = "explain_back"
        case stressTest = "stress_test"
        case park
        /// Answered briefly and parked; the last question is asked again.
        case aside
        /// See something about the work; the loop draws it.
        case show
        /// "Do you understand?"; nothing parked.
        case checkIn = "check_in"
        case adds
        case cancel
        case other
    }

    /// `request_intelligible`: could a careful listener act on it.
    public var requestIntelligible: Double? {
        get { _box.fields.requestIntelligible }
        set { _cow(); _box.fields.requestIntelligible = newValue }
        _modify { _cow(); yield &_box.fields.requestIntelligible }
    }
    /// Review or understand the pull request in play. Asked only with one in play.
    public var reviewsPullRequest: Double? {
        get { _box.fields.reviewsPullRequest }
        set { _cow(); _box.fields.reviewsPullRequest = newValue }
        _modify { _cow(); yield &_box.fields.reviewsPullRequest }
    }
    /// Reacting to the explanation on the board instead of a new question. Asked only with a skill island.
    public var explanationFeedback: Double? {
        get { _box.fields.explanationFeedback }
        set { _cow(); _box.fields.explanationFeedback = newValue }
        _modify { _cow(); yield &_box.fields.explanationFeedback }
    }
        public var agentRunMove: Choice<AgentRunMove>? {
            get { _box.fields.agentRunMove }
            set { _cow(); _box.fields.agentRunMove = newValue }
            _modify { _cow(); yield &_box.fields.agentRunMove }
        }
        public var answersQuestion: Choice<String>? {
            get { _box.fields.answersQuestion }
            set { _cow(); _box.fields.answersQuestion = newValue }
            _modify { _cow(); yield &_box.fields.answersQuestion }
        }
        public var takesRecommendation: Double? {
            get { _box.fields.takesRecommendation }
            set { _cow(); _box.fields.takesRecommendation = newValue }
            _modify { _cow(); yield &_box.fields.takesRecommendation }
        }
        /// P(true) of stop/wait for now; read by `loopWaits()` at `Decide.Thresholds.loopWait`.
        public var saysWait: Double? {
            get { _box.fields.saysWait }
            set { _cow(); _box.fields.saysWait = newValue }
            _modify { _cow(); yield &_box.fields.saysWait }
        }
        // `agent_can_start`, read by `workLoopOpen()` against `agentStartsAct`/`agentStartsAsk`.
        // `also_sends` ("option B, and send it"), read only by the loop's answer handler at `loopSend`.
        public var alsoSends: Double? {
            get { _box.fields.alsoSends }
            set { _cow(); _box.fields.alsoSends = newValue }
            _modify { _cow(); yield &_box.fields.alsoSends }
        }
        // Four levels; read only by level probability ("2" + "3"), never
        // the mean, at `Decide.Thresholds.loopEnoughCut`.
        public var enoughToStart: Score? {
            get { _box.fields.enoughToStart }
            set { _cow(); _box.fields.enoughToStart = newValue }
            _modify { _cow(); yield &_box.fields.enoughToStart }
        }
        public var agentCanStart: Double? {
            get { _box.fields.agentCanStart }
            set { _cow(); _box.fields.agentCanStart = newValue }
            _modify { _cow(); yield &_box.fields.agentCanStart }
        }
        public var brainstormMove: Choice<BrainstormMove>? {
            get { _box.fields.brainstormMove }
            set { _cow(); _box.fields.brainstormMove = newValue }
            _modify { _cow(); yield &_box.fields.brainstormMove }
        }
        /// The option or approach the person names.
        public var brainstormPick: Choice<String>? {
            get { _box.fields.brainstormPick }
            set { _cow(); _box.fields.brainstormPick = newValue }
            _modify { _cow(); yield &_box.fields.brainstormPick }
        }
        public var decideMove: Choice<DecideMove>? {
            get { _box.fields.decideMove }
            set { _cow(); _box.fields.decideMove = newValue }
            _modify { _cow(); yield &_box.fields.decideMove }
        }
        /// The option the reply picks.
        public var decidePick: Choice<String>? {
            get { _box.fields.decidePick }
            set { _cow(); _box.fields.decidePick = newValue }
            _modify { _cow(); yield &_box.fields.decidePick }
        }
        /// Read only through `act(cut:)`.
        public var personAct: Choice<PersonAct>? {
            get { _box.fields.personAct }
            set { _cow(); _box.fields.personAct = newValue }
            _modify { _cow(); yield &_box.fields.personAct }
        }
    /// Asked only while "Browse websites by voice" is on.
    public var wantsWebsite: Double? {
        get { _box.fields.wantsWebsite }
        set { _cow(); _box.fields.wantsWebsite = newValue }
        _modify { _cow(); yield &_box.fields.wantsWebsite }
    }
    public var urlKnown: Double? {
        get { _box.fields.urlKnown }
        set { _cow(); _box.fields.urlKnown = newValue }
        _modify { _cow(); yield &_box.fields.urlKnown }
    }
    public var bestRoute: Choice<BestRoute>? {
        get { _box.fields.bestRoute }
        set { _cow(); _box.fields.bestRoute = newValue }
        _modify { _cow(); yield &_box.fields.bestRoute }
    }
    /// Kept as Jev sent it; an unknown id or confidence below `PresentationSkill.confidenceFloor` reads
    /// as `general` in `PresentationSkillRegistry.resolve`.
    public var skill: Choice<String>? {
        get { _box.fields.skill }
        set { _cow(); _box.fields.skill = newValue }
        _modify { _cow(); yield &_box.fields.skill }
    }
    /// A skill match alone does not mean two requests teach the same idea.
    public var continuesSubject: Choice<String>? {
        get { _box.fields.continuesSubject }
        set { _cow(); _box.fields.continuesSubject = newValue }
        _modify { _cow(); yield &_box.fields.continuesSubject }
    }

    /// A layer or offer id, `next`, or `none`. Read by `heldPackFollowUp` on probabilities, never the confidence.
    public var packLayer: Choice<String>? {
        get { _box.fields.packLayer }
        set { _cow(); _box.fields.packLayer = newValue }
        _modify { _cow(); yield &_box.fields.packLayer }
    }
    public var skillConfidence: Double? { skill?.confidence }
    public var turnKind: Choice<TurnKind>? {
        get { _box.fields.turnKind }
        set { _cow(); _box.fields.turnKind = newValue }
        _modify { _cow(); yield &_box.fields.turnKind }
    }
    public var controlKind: Choice<ControlKind>? {
        get { _box.fields.controlKind }
        set { _cow(); _box.fields.controlKind = newValue }
        _modify { _cow(); yield &_box.fields.controlKind }
    }
    /// `nil` when none was named: the last shown walk.
    public var walkRoot: Choice<String>? {
        get { _box.fields.walkRoot }
        set { _cow(); _box.fields.walkRoot = newValue }
        _modify { _cow(); yield &_box.fields.walkRoot }
    }
    /// An `Address.optionKey` of `QuestionContext.walkSteps`.
    public var gotoStep: Choice<String>? {
        get { _box.fields.gotoStep }
        set { _cow(); _box.fields.gotoStep = newValue }
        _modify { _cow(); yield &_box.fields.gotoStep }
    }
    public var openTask: Choice<String>? {
        get { _box.fields.openTask }
        set { _cow(); _box.fields.openTask = newValue }
        _modify { _cow(); yield &_box.fields.openTask }
    }
    public var taskAction: Choice<TaskAction>? {
        get { _box.fields.taskAction }
        set { _cow(); _box.fields.taskAction = newValue }
        _modify { _cow(); yield &_box.fields.taskAction }
    }
    /// A `QuestionContext.boardTasks` key, `newTaskKey` or `noneKey`.
    public var whichTask: Choice<String>? {
        get { _box.fields.whichTask }
        set { _cow(); _box.fields.whichTask = newValue }
        _modify { _cow(); yield &_box.fields.whichTask }
    }
    public var taskSpecified: Double? {
        get { _box.fields.taskSpecified }
        set { _cow(); _box.fields.taskSpecified = newValue }
        _modify { _cow(); yield &_box.fields.taskSpecified }
    }
    /// The unsure band is read against this.
    public var needsWork: Double? {
        get { _box.fields.needsWork }
        set { _cow(); _box.fields.needsWork = newValue }
        _modify { _cow(); yield &_box.fields.needsWork }
    }
    /// A `QuestionContext.places` key, such as "the diagram".
    public var target: Choice<String>? {
        get { _box.fields.target }
        set { _cow(); _box.fields.target = newValue }
        _modify { _cow(); yield &_box.fields.target }
    }
    /// The next most probable place (not none, not a new island).
    public var targetRunnerUp: String? {
        get { _box.fields.targetRunnerUp }
        set { _cow(); _box.fields.targetRunnerUp = newValue }
        _modify { _cow(); yield &_box.fields.targetRunnerUp }
    }
    /// Confidence of a `none` answer. `nil` when Jev chose a place or did not answer.
    public var targetNone: Double? {
        get { _box.fields.targetNone }
        set { _cow(); _box.fields.targetNone = newValue }
        _modify { _cow(); yield &_box.fields.targetNone }
    }
    /// The place that already holds what the person wants to see or act on; `noneKey` when nothing is.
    public var thingOnBoard: Choice<String>? {
        get { _box.fields.thingOnBoard }
        set { _cow(); _box.fields.thingOnBoard = newValue }
        _modify { _cow(); yield &_box.fields.thingOnBoard }
    }
    public var namedPlace: Choice<NamedPlace>? {
        get { _box.fields.namedPlace }
        set { _cow(); _box.fields.namedPlace = newValue }
        _modify { _cow(); yield &_box.fields.namedPlace }
    }
    /// Asked only while a text caret is active.
    public var editMode: Choice<EditMode>? {
        get { _box.fields.editMode }
        set { _cow(); _box.fields.editMode = newValue }
        _modify { _cow(); yield &_box.fields.editMode }
    }
    public var collaborateOnBoard: Double? {
        get { _box.fields.collaborateOnBoard }
        set { _cow(); _box.fields.collaborateOnBoard = newValue }
        _modify { _cow(); yield &_box.fields.collaborateOnBoard }
    }
    /// 0 to 4 for the five levels.
    public var answerSize: Score? {
        get { _box.fields.answerSize }
        set { _cow(); _box.fields.answerSize = newValue }
        _modify { _cow(); yield &_box.fields.answerSize }
    }
    public var answerShape: Choice<AnswerShape>? {
        get { _box.fields.answerShape }
        set { _cow(); _box.fields.answerShape = newValue }
        _modify { _cow(); yield &_box.fields.answerShape }
    }
    /// Asked only while an offer is held.
    public var acceptsPendingOffer: Double? {
        get { _box.fields.acceptsPendingOffer }
        set { _cow(); _box.fields.acceptsPendingOffer = newValue }
        _modify { _cow(); yield &_box.fields.acceptsPendingOffer }
    }
    public var contextCoverage: Choice<Coverage>? {
        get { _box.fields.contextCoverage }
        set { _cow(); _box.fields.contextCoverage = newValue }
        _modify { _cow(); yield &_box.fields.contextCoverage }
    }
    /// Does the context state the answering fact or rule, not only text on the same topic.
    public var answerInContext: Double? {
        get { _box.fields.answerInContext }
        set { _cow(); _box.fields.answerInContext = newValue }
        _modify { _cow(); yield &_box.fields.answerInContext }
    }
    public var answerSource: Choice<AnswerSource>? {
        get { _box.fields.answerSource }
        set { _cow(); _box.fields.answerSource = newValue }
        _modify { _cow(); yield &_box.fields.answerSource }
    }
    /// Asked only during a drawing period.
    public var drawingSpeech: Choice<DrawingSpeech>? {
        get { _box.fields.drawingSpeech }
        set { _cow(); _box.fields.drawingSpeech = newValue }
        _modify { _cow(); yield &_box.fields.drawingSpeech }
    }
    /// Asked while the person speaks.
    public var needsBoardMemory: Double? {
        get { _box.fields.needsBoardMemory }
        set { _cow(); _box.fields.needsBoardMemory = newValue }
        _modify { _cow(); yield &_box.fields.needsBoardMemory }
    }
    /// Asked on the pass after a recall.
    public var explicitBackgroundAction: Double? {
        get { _box.fields.explicitBackgroundAction }
        set { _cow(); _box.fields.explicitBackgroundAction = newValue }
        _modify { _cow(); yield &_box.fields.explicitBackgroundAction }
    }
    /// Asked only with `which_part`.
    public var namesPart: Double? {
        get { _box.fields.namesPart }
        set { _cow(); _box.fields.namesPart = newValue }
        _modify { _cow(); yield &_box.fields.namesPart }
    }
    /// A `QuestionContext.partOptions` key.
    public var whichPart: Choice<String>? {
        get { _box.fields.whichPart }
        set { _cow(); _box.fields.whichPart = newValue }
        _modify { _cow(); yield &_box.fields.whichPart }
    }
    /// Shown it worked through: step by step, or with an example or numbers.
    public var wantsWalk: Double? {
        get { _box.fields.wantsWalk }
        set { _cow(); _box.fields.wantsWalk = newValue }
        _modify { _cow(); yield &_box.fields.wantsWalk }
    }
    /// An island key (or the whiteboard), or `notOnBoardKey`.
    public var walkSubject: Choice<String>? {
        get { _box.fields.walkSubject }
        set { _cow(); _box.fields.walkSubject = newValue }
        _modify { _cow(); yield &_box.fields.walkSubject }
    }
    /// A place key or `newSubjectKey`. Read only by the place layer, on its probabilities.
    public var followsUp: Choice<String>? {
        get { _box.fields.followsUp }
        set { _cow(); _box.fields.followsUp = newValue }
        _modify { _cow(); yield &_box.fields.followsUp }
    }
    /// 0 cannot be told, 1 two readings fit equally, 2 one is likely, 3 one clear reading.
    public var oneReading: Score? {
        get { _box.fields.oneReading }
        set { _cow(); _box.fields.oneReading = newValue }
        _modify { _cow(); yield &_box.fields.oneReading }
    }
    /// The main subject of one island, not only mentioned in passing.
    public var subjectOnBoard: Double? {
        get { _box.fields.subjectOnBoard }
        set { _cow(); _box.fields.subjectOnBoard = newValue }
        _modify { _cow(); yield &_box.fields.subjectOnBoard }
    }
    /// A `QuestionContext.documentKinds` id.
    public var documentKind: Choice<String>? {
        get { _box.fields.documentKind }
        set { _cow(); _box.fields.documentKind = newValue }
        _modify { _cow(); yield &_box.fields.documentKind }
    }
    /// A `QuestionContext.pendingChoices` key.
    public var offerChoice: Choice<String>? {
        get { _box.fields.offerChoice }
        set { _cow(); _box.fields.offerChoice = newValue }
        _modify { _cow(); yield &_box.fields.offerChoice }
    }
    // Collect and rank. Full probabilities are kept; `Decide.WhichActionRanker`
    // drops actions no rule proposed and rescales the rest.
    public var whichAction: Choice<String>? {
        get { _box.fields.whichAction }
        set { _cow(); _box.fields.whichAction = newValue }
        _modify { _cow(); yield &_box.fields.whichAction }
    }
    /// Read by `Decide.TurnRules.withBackgroundWork`.
    public var alsoBackgroundWork: Double? {
        get { _box.fields.alsoBackgroundWork }
        set { _cow(); _box.fields.alsoBackgroundWork = newValue }
        _modify { _cow(); yield &_box.fields.alsoBackgroundWork }
    }
    /// Read only by `edit_document`. Asked only while a document on screen holds an image.
    public var removesImage: Double? {
        get { _box.fields.removesImage }
        set { _cow(); _box.fields.removesImage = newValue }
        _modify { _cow(); yield &_box.fields.removesImage }
    }
    /// Read by the `what_if` action; probabilities kept. `nil` also when answered none.
    public var whatIfCase: Choice<String>? {
        get { _box.fields.whatIfCase }
        set { _cow(); _box.fields.whatIfCase = newValue }
        _modify { _cow(); yield &_box.fields.whatIfCase }
    }
    /// `overview`, `verdict`, `part`, `deeper`, `apply` or `other`. Read by `source_answer`; probabilities kept.
    public var sourceQuestion: Choice<String>? {
        get { _box.fields.sourceQuestion }
        set { _cow(); _box.fields.sourceQuestion = newValue }
        _modify { _cow(); yield &_box.fields.sourceQuestion }
    }
    public var refersToDrawing: Double? {
        get { _box.fields.refersToDrawing }
        set { _cow(); _box.fields.refersToDrawing = newValue }
        _modify { _cow(); yield &_box.fields.refersToDrawing }
    }
    /// Asked while a document is open for editing.
    public var blockShape: Choice<BlockShape>? {
        get { _box.fields.blockShape }
        set { _cow(); _box.fields.blockShape = newValue }
        _modify { _cow(); yield &_box.fields.blockShape }
    }
    /// Asked when the turn could be work; read only on the final transcript, by `heldForRest` (and the empty brief).
    public var requestFinished: Double? {
        get { _box.fields.requestFinished }
        set { _cow(); _box.fields.requestFinished = newValue }
        _modify { _cow(); yield &_box.fields.requestFinished }
    }
    /// Asked when the turn could be work.
    public var detailedBrief: Double? {
        get { _box.fields.detailedBrief }
        set { _cow(); _box.fields.detailedBrief = newValue }
        _modify { _cow(); yield &_box.fields.detailedBrief }
    }
    /// Logged only.
    public var purpose: Choice<Purpose>? {
        get { _box.fields.purpose }
        set { _cow(); _box.fields.purpose = newValue }
        _modify { _cow(); yield &_box.fields.purpose }
    }
    /// Logged only.
    public var namedFormat: Choice<NamedFormat>? {
        get { _box.fields.namedFormat }
        set { _cow(); _box.fields.namedFormat = newValue }
        _modify { _cow(); yield &_box.fields.namedFormat }
    }
    /// 0 to 4. Logged only.
    public var explanationNeed: Score? {
        get { _box.fields.explanationNeed }
        set { _cow(); _box.fields.explanationNeed = newValue }
        _modify { _cow(); yield &_box.fields.explanationNeed }
    }
    /// Logged only.
    public var exactValues: Double? {
        get { _box.fields.exactValues }
        set { _cow(); _box.fields.exactValues = newValue }
        _modify { _cow(); yield &_box.fields.exactValues }
    }
    /// Read by the agent run, which then returns real images from the pages it read.
    public var needsImages: Double? {
        get { _box.fields.needsImages }
        set { _cow(); _box.fields.needsImages = newValue }
        _modify { _cow(); yield &_box.fields.needsImages }
    }
    // At or above `changesProjectCut` the lookup run may write (also under
    // a pack); below it, read-only; unanswered, the settings' permissions stand.
    public var changesProject: Double? {
        get { _box.fields.changesProject }
        set { _cow(); _box.fields.changesProject = newValue }
        _modify { _cow(); yield &_box.fields.changesProject }
    }
    // At or above `mockupFidelityCut` render_mockup draws the real screen
    // from code; else the flow's steps. Never starts a question.
    public var fidelity: Double? {
        get { _box.fields.fidelity }
        set { _cow(); _box.fields.fidelity = newValue }
        _modify { _cow(); yield &_box.fields.fidelity }
    }
    public var actsOnThings: Double? {
        get { _box.fields.actsOnThings }
        set { _cow(); _box.fields.actsOnThings = newValue }
        _modify { _cow(); yield &_box.fields.actsOnThings }
    }
    public var stateChanges: Double? {
        get { _box.fields.stateChanges }
        set { _cow(); _box.fields.stateChanges = newValue }
        _modify { _cow(); yield &_box.fields.stateChanges }
    }
    /// Flowchart.
    public var branches: Double? {
        get { _box.fields.branches }
        set { _cow(); _box.fields.branches = newValue }
        _modify { _cow(); yield &_box.fields.branches }
    }
    /// Sequence diagram.
    public var actorsExchange: Double? {
        get { _box.fields.actorsExchange }
        set { _cow(); _box.fields.actorsExchange = newValue }
        _modify { _cow(); yield &_box.fields.actorsExchange }
    }
    public var timeOrder: Double? {
        get { _box.fields.timeOrder }
        set { _cow(); _box.fields.timeOrder = newValue }
        _modify { _cow(); yield &_box.fields.timeOrder }
    }
    /// Cause chain.
    public var causalChain: Double? {
        get { _box.fields.causalChain }
        set { _cow(); _box.fields.causalChain = newValue }
        _modify { _cow(); yield &_box.fields.causalChain }
    }
    public var compares: Double? {
        get { _box.fields.compares }
        set { _cow(); _box.fields.compares = newValue }
        _modify { _cow(); yield &_box.fields.compares }
    }
    public var implement: Double? {
        get { _box.fields.implement }
        set { _cow(); _box.fields.implement = newValue }
        _modify { _cow(); yield &_box.fields.implement }
    }
    public var newcomer: Double? {
        get { _box.fields.newcomer }
        set { _cow(); _box.fields.newcomer = newValue }
        _modify { _cow(); yield &_box.fields.newcomer }
    }
    public var youCanChangeIt: Double? {
        get { _box.fields.youCanChangeIt }
        set { _cow(); _box.fields.youCanChangeIt = newValue }
        _modify { _cow(); yield &_box.fields.youCanChangeIt }
    }
    /// Asked in the explain call and whenever the skill question is asked: a non-whiteboard-first pack's
    /// opening reads it against `learnWhiteboardCut`; the ask to draw reads it against `askDrawHigh`/`askDrawLow`.
    public var onDataStructure: Double? {
        get { _box.fields.onDataStructure }
        set { _cow(); _box.fields.onDataStructure = newValue }
        _modify { _cow(); yield &_box.fields.onDataStructure }
    }
    /// Architecture.
    public var structureOnly: Double? {
        get { _box.fields.structureOnly }
        set { _cow(); _box.fields.structureOnly = newValue }
        _modify { _cow(); yield &_box.fields.structureOnly }
    }
    /// Swimlane.
    public var handsOff: Double? {
        get { _box.fields.handsOff }
        set { _cow(); _box.fields.handsOff = newValue }
        _modify { _cow(); yield &_box.fields.handsOff }
    }
    /// State machine.
    public var namedStates: Double? {
        get { _box.fields.namedStates }
        set { _cow(); _box.fields.namedStates = newValue }
        _modify { _cow(); yield &_box.fields.namedStates }
    }
    /// Schema.
    public var tablesAndRelations: Double? {
        get { _box.fields.tablesAndRelations }
        set { _cow(); _box.fields.tablesAndRelations = newValue }
        _modify { _cow(); yield &_box.fields.tablesAndRelations }
    }
    /// Data flow.
    public var dataPath: Double? {
        get { _box.fields.dataPath }
        set { _cow(); _box.fields.dataPath = newValue }
        _modify { _cow(); yield &_box.fields.dataPath }
    }
    /// Pipeline.
    public var fixedStages: Double? {
        get { _box.fields.fixedStages }
        set { _cow(); _box.fields.fixedStages = newValue }
        _modify { _cow(); yield &_box.fields.fixedStages }
    }
    /// Said vs built.
    public var planVersusBuilt: Double? {
        get { _box.fields.planVersusBuilt }
        set { _cow(); _box.fields.planVersusBuilt = newValue }
        _modify { _cow(); yield &_box.fields.planVersusBuilt }
    }
    /// Chart; the chart way is never chosen without it. Event times are a timeline, not a plot.
    public var measuredNumbers: Double? {
        get { _box.fields.measuredNumbers }
        set { _cow(); _box.fields.measuredNumbers = newValue }
        _modify { _cow(); yield &_box.fields.measuredNumbers }
    }
    /// The leading option and its probability (never the confidence). `nil` with no probabilities.
    public var namedPicture: (kind: NamedPicture, p: Double)? {
        guard let scores = probabilities[Key.namedPicture.rawValue],
              let top = scores.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }),
              let kind = NamedPicture(rawValue: top.key) else { return nil }
        return (kind, top.value)
    }

    /// By question key, for the log.
    public var probabilities: [String: [String: Double]] {
        get { _box.fields.probabilities }
        set { _cow(); _box.fields.probabilities = newValue }
        _modify { _cow(); yield &_box.fields.probabilities }
    }

    public init(requestIntelligible: Double? = nil, turnKind: Choice<TurnKind>? = nil,
                controlKind: Choice<ControlKind>? = nil, walkRoot: Choice<String>? = nil,
                gotoStep: Choice<String>? = nil, openTask: Choice<String>? = nil,
                taskAction: Choice<TaskAction>? = nil, taskSpecified: Double? = nil,
                needsWork: Double? = nil, target: Choice<String>? = nil,
                thingOnBoard: Choice<String>? = nil,
                namedPlace: Choice<NamedPlace>? = nil, editMode: Choice<EditMode>? = nil,
                collaborateOnBoard: Double? = nil, answerSize: Score? = nil,
                answerShape: Choice<AnswerShape>? = nil, acceptsPendingOffer: Double? = nil,
                contextCoverage: Choice<Coverage>? = nil, needsBoardMemory: Double? = nil,
                explicitBackgroundAction: Double? = nil, namesPart: Double? = nil,
                whichPart: Choice<String>? = nil, wantsWalk: Double? = nil,
                walkSubject: Choice<String>? = nil, oneReading: Score? = nil,
                subjectOnBoard: Double? = nil, documentKind: Choice<String>? = nil,
                offerChoice: Choice<String>? = nil, blockShape: Choice<BlockShape>? = nil,
                requestFinished: Double? = nil, detailedBrief: Double? = nil,
                purpose: Choice<Purpose>? = nil, namedFormat: Choice<NamedFormat>? = nil,
                explanationNeed: Score? = nil, exactValues: Double? = nil, answerInContext: Double? = nil,
                answerSource: Choice<AnswerSource>? = nil, needsImages: Double? = nil) {
        _box = _Box(_Fields())
        self.needsImages = needsImages
        self.answerInContext = answerInContext
        self.answerSource = answerSource
        self.purpose = purpose
        self.namedFormat = namedFormat
        self.explanationNeed = explanationNeed
        self.exactValues = exactValues
        self.requestFinished = requestFinished
        self.detailedBrief = detailedBrief
        self.blockShape = blockShape
        self.subjectOnBoard = subjectOnBoard
        self.documentKind = documentKind
        self.offerChoice = offerChoice
        self.wantsWalk = wantsWalk
        self.walkSubject = walkSubject
        self.oneReading = oneReading
        self.requestIntelligible = requestIntelligible
        self.turnKind = turnKind
        self.controlKind = controlKind
        self.walkRoot = walkRoot
        self.gotoStep = gotoStep
        self.openTask = openTask
        self.taskAction = taskAction
        self.taskSpecified = taskSpecified
        self.needsWork = needsWork
        self.target = target
        self.thingOnBoard = thingOnBoard
        self.namedPlace = namedPlace
        self.editMode = editMode
        self.collaborateOnBoard = collaborateOnBoard
        self.answerSize = answerSize
        self.answerShape = answerShape
        self.acceptsPendingOffer = acceptsPendingOffer
        self.contextCoverage = contextCoverage
        self.needsBoardMemory = needsBoardMemory
        self.explicitBackgroundAction = explicitBackgroundAction
        self.namesPart = namesPart
        self.whichPart = whichPart
    }

    /// A missing, malformed or unknown answer is left unanswered; nothing here fails a turn.
    public init(answers: [String: Any]) {
        self.init()
        func answer(_ key: Key) -> [String: Any]? { answers[key.rawValue] as? [String: Any] }
        func number(_ value: Any?) -> Double? {
            // JSON booleans bridge to NSNumber too; they are not an answer.
            guard let number = value as? NSNumber, !JSONObjectValues.isBoolean(number) else { return nil }
            return number.doubleValue
        }
        func noul(_ key: Key) -> Double? { number(answer(key)?["noul"]) }
        func confidence(_ key: Key) -> Double { number(answer(key)?["confidence"]) ?? 0 }
        func choice<Value: RawRepresentable<String> & Sendable & Equatable>(_ key: Key) -> Choice<Value>? {
            guard let raw = answer(key)?["choice"] as? String, let value = Value(rawValue: raw) else { return nil }
            return Choice(value, confidence: confidence(key))
        }
        // "none" refers to nothing. `thing_on_board` keeps it: the decider must not fall back to word matching.
        func reference(_ key: Key) -> Choice<String>? {
            guard let raw = answer(key)?["choice"] as? String, !raw.isEmpty, raw != "none" else { return nil }
            return Choice(raw, confidence: confidence(key))
        }
        func score(_ key: Key) -> Score? {
            guard let value = number(answer(key)?["score"]) else { return nil }
            return Score(score: value, confidence: confidence(key))
        }
        // Folds `new_island` and every island into `.island`, whose confidence is their probabilities added;
        // per-island probabilities stay for the place layer.
        func foldedNamedPlace() -> Choice<NamedPlace>? {
            guard let raw = answer(.namedPlace)?["choice"] as? String, !raw.isEmpty else { return nil }
            let value = NamedPlace(rawValue: raw) ?? .island
            guard value == .island, let shares = answer(.namedPlace)?["probabilities"] as? [String: Any] else {
                return Choice(value, confidence: confidence(.namedPlace))
            }
            let skipped: Set<String> = [NamedPlace.none.rawValue, NamedPlace.whiteboard.rawValue]
            let island = shares.filter { !skipped.contains($0.key) }.compactMap { number($0.value) }.reduce(0, +)
            return Choice(value, confidence: island)
        }

        self.init(
            requestIntelligible: noul(.requestIntelligible),
            turnKind: choice(.turnKind),
            controlKind: choice(.controlKind),
            walkRoot: reference(.walkRoot),
            gotoStep: reference(.gotoStep),
            openTask: reference(.openTask),
            taskAction: choice(.taskAction),
            taskSpecified: noul(.taskSpecified),
            needsWork: noul(.needsWork),
            target: reference(.target),
            thingOnBoard: reference(.thingOnBoard)
                ?? (answer(.thingOnBoard)?["choice"] as? String == Self.noneKey
                    ? Choice(Self.noneKey, confidence: confidence(.thingOnBoard)) : nil),
            namedPlace: foldedNamedPlace(),
            editMode: choice(.editMode),
            collaborateOnBoard: noul(.collaborateOnBoard),
            answerSize: score(.answerSize),
            answerShape: choice(.answerShape),
            acceptsPendingOffer: noul(.acceptsPendingOffer),
            contextCoverage: choice(.contextCoverage),
            needsBoardMemory: noul(.needsBoardMemory),
            explicitBackgroundAction: noul(.explicitBackgroundAction),
            namesPart: noul(.namesPart),
            whichPart: reference(.whichPart),
            wantsWalk: noul(.wantsWalk),
            walkSubject: reference(.walkSubject),
            oneReading: score(.oneReading),
            subjectOnBoard: noul(.subjectOnBoard),
            documentKind: reference(.documentKind),
            offerChoice: reference(.offerChoice),
            blockShape: choice(.blockShape),
            requestFinished: noul(.requestFinished),
            detailedBrief: noul(.detailedBrief),
            purpose: choice(.purpose),
            namedFormat: choice(.namedFormat),
            explanationNeed: score(.explanationNeed),
            exactValues: noul(.exactValues),
            answerInContext: noul(.answerInContext),
            answerSource: choice(.answerSource),
            needsImages: noul(.needsImages))
        changesProject = noul(.changesProject)
        fidelity = noul(.fidelity)
        whichAction = reference(.whichAction)
        alsoBackgroundWork = noul(.alsoBackgroundWork)
        followsUp = reference(.followsUp)
        removesImage = noul(.removesImage)
        whatIfCase = reference(.whatIfCase)
        sourceQuestion = reference(.sourceQuestion)
        refersToDrawing = noul(.refersToDrawing)
        actsOnThings = noul(.actsOnThings)
        stateChanges = noul(.stateChanges)
        branches = noul(.branches)
        actorsExchange = noul(.actorsExchange)
        timeOrder = noul(.timeOrder)
        causalChain = noul(.causalChain)
        compares = noul(.compares)
        implement = noul(.implement)
        newcomer = noul(.newcomer)
        youCanChangeIt = noul(.youCanChangeIt)
        onDataStructure = noul(.onDataStructure)
        structureOnly = noul(.structureOnly)
        handsOff = noul(.handsOff)
        namedStates = noul(.namedStates)
        tablesAndRelations = noul(.tablesAndRelations)
        dataPath = noul(.dataPath)
        fixedStages = noul(.fixedStages)
        planVersusBuilt = noul(.planVersusBuilt)
        measuredNumbers = noul(.measuredNumbers)
        if let raw = answer(.continuesSubject)?["choice"] as? String, ["same", "new"].contains(raw) {
            continuesSubject = Choice(raw, confidence: confidence(.continuesSubject))
        }
        drawingSpeech = choice(.drawingSpeech)
        reviewsPullRequest = noul(.reviewsPullRequest)
        explanationFeedback = noul(.explanationFeedback)
        agentRunMove = choice(.agentRunMove)
        answersQuestion = reference(.answersQuestion)
        takesRecommendation = noul(.takesRecommendation)
        saysWait = noul(.saysWait)
        alsoSends = noul(.alsoSends)
        enoughToStart = score(.enoughToStart)
        agentCanStart = noul(.agentCanStart)
        brainstormMove = choice(.brainstormMove)
        brainstormPick = reference(.brainstormPick)
        decideMove = choice(.decideMove)
        decidePick = reference(.decidePick)
        personAct = choice(.personAct)
        wantsWebsite = noul(.wantsWebsite)
        urlKnown = noul(.urlKnown)
        bestRoute = choice(.bestRoute)
        if let raw = answer(.skill)?["choice"] as? String, !raw.isEmpty {
            // Jev can write `code_change` for `code-change`.
            skill = Choice(PresentationSkill.normalisedID(raw), confidence: confidence(.skill))
        }
        if let raw = answer(.packLayer)?["choice"] as? String, !raw.isEmpty {
            packLayer = Choice(raw, confidence: confidence(.packLayer))
        }
        if let raw = answer(.whichTask)?["choice"] as? String, !raw.isEmpty {
            whichTask = Choice(raw, confidence: confidence(.whichTask))
        }
        for key in Self.probabilityKeys + Self.presentationKeys {
            guard let raw = answer(key)?["probabilities"] as? [String: Any] else { continue }
            probabilities[key.rawValue] = raw.compactMapValues { number($0) }
        }
        if answer(.target)?["choice"] as? String == Self.noneKey { targetNone = confidence(.target) }
        if let probabilities = answer(.target)?["probabilities"] as? [String: Any] {
            let chosen = answer(.target)?["choice"] as? String
            targetRunnerUp = probabilities.compactMap { key, value -> (String, Double)? in
                guard key != chosen, key != Self.noneKey, key != Self.newIslandKey,
                      let p = number(value), p > 0 else { return nil }
                return (key, p)
            }.max { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 < $1.1 }?.0
        }
    }

    public init(json data: Data) {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        self.init(answers: object ?? [:])
    }
}

extension JevAnswers {
    /// Highest score among the options that address Canvas: from the probabilities when sent, else the
    /// chosen option's confidence when it is one of them.
    public var drawingSpeechAddressScore: Double? {
        let options = DrawingSpeech.addressesCanvas.map(\.rawValue)
        if let scores = probabilities[Key.drawingSpeech.rawValue], !scores.isEmpty {
            return options.compactMap { scores[$0] }.max() ?? 0
        }
        guard let chosen = drawingSpeech else { return nil }
        return DrawingSpeech.addressesCanvas.contains(chosen.value) ? chosen.confidence : 0
    }
}

// MARK: - The questions

extension JevAnswers {

    /// The key Jev answers with and the label it reads.
    public struct Option: Sendable, Equatable, Codable {
        public let key: String
        public let label: String

        public init(key: String, label: String) {
            self.key = key
            self.label = label
        }
    }

    /// Questions with nothing to be read against are not asked.
    public struct QuestionContext: Sendable, Equatable {
        /// Canvas is waiting on an answer to its offer.
        public var hasPendingOffer: Bool
        public var openTasks: [Option]
        /// Labels are the task label and latest instructions. `which_task` is asked even when empty: `new`
        /// and `none` still tell work on a new task from a question.
        public var boardTasks: [Option] = []
        public var places: [Option]
        /// The islands of `places` alone, each its own `named_place` option.
        public var islands: [Option] = []
        /// Prepared, unshown things for the subject; offered beside `places` in `target` and `thing_on_board`.
        public var ready: [Option] = []
        public var walks: [Option]
        /// The steps of the walk a bare control means, in order.
        public var walkSteps: [Option]
        public var caretActive: Bool
        /// "Browse websites by voice" is on: the browser questions are asked.
        public var browsesWeb = false
        /// The early call, or a pause call with no early call.
        public var asksBoardMemory: Bool
        /// The pass after a recall: asks explicit work and post-recall coverage.
        public var afterRecall: Bool
        /// Only `names_part` and `which_part` are asked, over `partOptions`.
        public var placeStep: Bool = false
        /// Empty: neither part question is asked.
        public var partOptions: [Option] = []
        /// `edit` and `edit_mode` are asked even with no caret.
        public var editableOnScreen: Bool = false
        public var writingDocument: String?
        /// Empty: `document_kind` is not asked.
        public var documentKinds: [Option] = []
        /// A held `.choosePart` question's options. Empty: `offer_choice` is not asked.
        public var pendingChoices: [Option] = []
        /// `which_part` reads the document's blocks, not a shown island's parts.
        public var partsAreEditTarget: Bool = false
        // `drawing_speech` is asked only during a drawing period.
        public var drawingPeriod: Bool = false
        /// As `PullRequestInPlay.described`. Set: `reviews_pull_request` is asked.
        public var pullRequest: String?
        /// One option per skill. Empty: `skill` is not asked.
        public var presentationSkills: [Option] = []
        /// The pack whose subject the board holds, as Jev is told it. Set: `pack_layer` is asked.
        public var heldPack: String?
        public var packLayers: [Option] = []
        /// `detailed_brief` is asked. Not during a part walk, a part choice, or dictation.
        public var mayBeWork: Bool = false
        /// Every `Decide.ActionCatalogue` action. Empty: `which_action` is not asked.
        public var actionOptions: [Option] = []
        /// The live loop, named so `which_action` knows a move on it (sending included) is the loop's.
        public var liveLoop: String?
        /// `removes_image` is asked.
        public var documentHasImages: Bool = false
        /// Empty: `what_if_case` is not asked.
        public var whatIfCases: [Option] = []
        /// `source_question` is asked.
        public var sourceHeld: Bool = false
        /// `refers_to_drawing` is asked.
        public var drawingOnWhiteboard: Bool = false
        /// `explanation_feedback` is asked.
        public var explanationOnBoard: Bool = false
        /// Open questions keyed by id; `agentRunAsked` is the last one. False: none of the three is asked.
        public var agentRunPreparing: Bool = false
        public var agentRunQuestions: [Option] = []
        public var agentRunAsked: String?
        /// False: none of the brainstorm questions is asked.
        public var brainstormPreparing: Bool = false
        public var brainstormQuestions: [Option] = []
        public var brainstormPicks: [Option] = []
        public var brainstormAsked: String?
        public var brainstormPhase: String?
        /// False: none of the decision questions is asked.
        public var decisionPreparing: Bool = false
        public var decisionOptions: [Option] = []
        public var decisionPhase: String?
        public var decisionAsked: String?
        // Set only when `enough_to_start` can change the outcome. `nil`: not asked.
        public var loopEnoughCard: String?

        public init(hasPendingOffer: Bool = false, openTasks: [Option] = [], places: [Option] = [],
                    walks: [Option] = [], walkSteps: [Option] = [], caretActive: Bool = false,
                    asksBoardMemory: Bool = false, afterRecall: Bool = false, partOptions: [Option] = []) {
            self.partOptions = partOptions
            self.hasPendingOffer = hasPendingOffer
            self.openTasks = openTasks
            self.places = places
            self.walks = walks
            self.walkSteps = walkSteps
            self.caretActive = caretActive
            self.asksBoardMemory = asksBoardMemory
            self.afterRecall = afterRecall
        }
    }

    /// The final call's questions. `needs_board_memory` is asked here too, so the coverage gate is never blind.
    public static func questions(for context: QuestionContext) -> [String: Any] {
        if context.placeStep {
            guard !context.partOptions.isEmpty else { return [:] }
            return [Key.namesPart.rawValue: namesPartQuestion,
                    Key.whichPart.rawValue: whichPartQuestion(context.partOptions)]
        }
        var questions: [Key: [String: Any]] = [
            .requestIntelligible: requestIntelligibleQuestion,
            // Every final: the hold for the rest of a spoken request reads it on any plan.
            .requestFinished: requestFinishedQuestion,
            .turnKind: turnKindQuestion(context),
            .controlKind: controlKindQuestionAll,
            .taskSpecified: taskSpecifiedQuestion,
            .needsWork: needsWorkQuestion,
            .namedPlace: namedPlaceQuestion(context.islands),
            .collaborateOnBoard: collaborateOnBoardQuestion,
            .answerSize: answerSizeQuestion,
            .answerShape: answerShapeQuestion,
            .purpose: purposeQuestion,
            .namedFormat: namedFormatQuestion,
            .explanationNeed: explanationNeedQuestion,
            .exactValues: exactValuesQuestion,
            .needsImages: needsImagesQuestion,
            .changesProject: changesProjectQuestion,
            .contextCoverage: context.afterRecall ? postRecallContextCoverageQuestion : contextCoverageQuestion,
            .answerInContext: answerInContextQuestion,
            .answerSource: answerSourceQuestion,
            .needsBoardMemory: needsBoardMemoryQuestion,
            .personAct: personActQuestion,
        ]
        if !context.islands.isEmpty { questions[.sameAnswer] = sameAnswerQuestion(context.islands) }
        if context.afterRecall { questions[.explicitBackgroundAction] = explicitBackgroundActionQuestion }
        if context.hasPendingOffer { questions[.acceptsPendingOffer] = acceptsPendingOfferQuestion }
        if !context.openTasks.isEmpty {
            questions[.openTask] = openTaskQuestion(context.openTasks)
            questions[.taskAction] = taskActionQuestion
        }
        if !context.places.isEmpty || !context.ready.isEmpty {
            questions[.target] = targetQuestion(context.places + context.ready)
            questions[.thingOnBoard] = thingOnBoardQuestion(context.places + context.ready)
        }
        if !context.places.isEmpty {
            questions[.walkSubject] = walkSubjectQuestion(context.places)
            questions[.followsUp] = followsUpQuestion(context.places)
            questions[.subjectOnBoard] = subjectOnBoardQuestion
        }
        questions[.wantsWalk] = wantsWalkQuestion
        questions[.oneReading] = oneReadingQuestion
        questions[.whichTask] = whichTaskQuestion(context.boardTasks)
        if !context.walks.isEmpty { questions[.walkRoot] = walkRootQuestion(context.walks) }
        if !context.walkSteps.isEmpty { questions[.gotoStep] = gotoStepQuestion(context.walkSteps) }
        if context.caretActive || context.editableOnScreen {
            questions[.editMode] = editModeQuestion
            questions[.blockShape] = blockShapeQuestion
        }
        if !context.partOptions.isEmpty {
            questions[.namesPart] = namesPartQuestion
            questions[.whichPart] = context.partsAreEditTarget
                ? editPartQuestion(context.partOptions) : whichPartQuestion(context.partOptions)
        }
        if !context.documentKinds.isEmpty { questions[.documentKind] = documentKindQuestion(context.documentKinds) }
        if !context.pendingChoices.isEmpty { questions[.offerChoice] = offerChoiceQuestion(context.pendingChoices) }
        if !context.actionOptions.isEmpty {
            questions[.whichAction] = whichActionQuestion(context.actionOptions, liveLoop: context.liveLoop)
            questions[.alsoBackgroundWork] = alsoBackgroundWorkQuestion
        }
        // Asked in the same call so the builder reads it on the plan the voice starts on.
        if context.actionOptions.contains(where: { $0.key == "render_mockup" }) {
            questions[.fidelity] = fidelityQuestion
        }
        if context.documentHasImages { questions[.removesImage] = removesImageQuestion }
        if !context.whatIfCases.isEmpty { questions[.whatIfCase] = whatIfCaseQuestion(context.whatIfCases) }
        if context.sourceHeld { questions[.sourceQuestion] = sourceQuestionQuestion }
        if context.drawingOnWhiteboard { questions[.refersToDrawing] = refersToDrawingQuestion }
        if context.mayBeWork { questions[.detailedBrief] = detailedBriefQuestion }
        if context.drawingPeriod { questions[.drawingSpeech] = drawingSpeechQuestion }
        if !context.presentationSkills.isEmpty {
            questions[.skill] = skillQuestion(context.presentationSkills, pullRequest: context.pullRequest,
                                              heldPack: context.heldPack)
        // The turn call asks every explain-way question, so a pack's picture is
        // chosen once by the same ExplainWay selection as an explain answer.
            for key in explainWayKeys { questions[key] = explainWayQuestions[key] }
        }
        if let heldPack = context.heldPack {
            questions[.continuesSubject] = [
                "type": "choice",
                "instructions": "Is the newest request about the same subject as \(heldPack)?",
                "criteria": [
                    "same": "The request continues that subject, including a question about why it works or how it gets faster",
                    "new": "The request introduces a different subject, even when it uses the same presentation skill",
                ],
            ]
        }
        if let heldPack = context.heldPack, !context.packLayers.isEmpty {
            questions[.packLayer] = packLayerQuestion(heldPack, layers: context.packLayers)
        }
        if let pullRequest = context.pullRequest {
            questions[.reviewsPullRequest] = reviewsPullRequestQuestion(pullRequest)
        }
        if context.explanationOnBoard { questions[.explanationFeedback] = explanationFeedbackQuestion }
        if context.agentRunPreparing {
            questions[.agentRunMove] = agentRunMoveQuestion(asked: context.agentRunAsked)
            questions[.answersQuestion] = answersQuestionQuestion(context.agentRunQuestions)
            questions[.takesRecommendation] = takesRecommendationQuestion
            questions[.saysWait] = saysWaitQuestion
            questions[.alsoSends] = alsoSendsQuestion
            if let card = context.loopEnoughCard { questions[.enoughToStart] = enoughToStartQuestion(card) }
        } else if context.brainstormPreparing {
            questions[.brainstormMove] = brainstormMoveQuestion(asked: context.brainstormAsked,
                                                                phase: context.brainstormPhase)
            if !context.brainstormQuestions.isEmpty {
                questions[.answersQuestion] = answersQuestionQuestion(context.brainstormQuestions, about: "what to build")
            }
            if !context.brainstormPicks.isEmpty {
                questions[.brainstormPick] = brainstormPickQuestion(context.brainstormPicks)
            }
            questions[.takesRecommendation] = takesRecommendationQuestion
            questions[.saysWait] = saysWaitQuestion
            questions[.alsoSends] = alsoSendsQuestion
            if let card = context.loopEnoughCard { questions[.enoughToStart] = enoughToStartQuestion(card) }
        } else if context.decisionPreparing {
            questions[.decideMove] = decideMoveQuestion(asked: context.decisionAsked, phase: context.decisionPhase)
            if !context.decisionOptions.isEmpty {
                questions[.decidePick] = decidePickQuestion(context.decisionOptions)
            }
        }
        // Routes work between Brainstorm and the agent run while no loop is prepared.
        if context.mayBeWork, !context.presentationSkills.isEmpty, !context.agentRunPreparing,
           !context.brainstormPreparing, !context.decisionPreparing {
            questions[.agentCanStart] = agentCanStartQuestion
        }
        // Voice web browsing is experimental, off by default.
        if context.browsesWeb {
            questions[.wantsWebsite] = wantsWebsiteQuestion
            questions[.urlKnown] = urlKnownQuestion
            questions[.bestRoute] = bestRouteQuestion
        }
        return Dictionary(uniqueKeysWithValues: questions.map { ($0.key.rawValue, $0.value as Any) })
    }

    /// Without `request_intelligible` and `request_finished`: a partial is cut mid-sentence. Always asks
    /// `needs_board_memory`.
    public static func pauseQuestions(for context: QuestionContext) -> [String: Any] {
        var questions = questions(for: context)
        questions[Key.requestIntelligible.rawValue] = nil
        questions[Key.requestFinished.rawValue] = nil
        return questions
    }

    public static var earlyQuestions: [String: Any] {
        [Key.needsBoardMemory.rawValue: needsBoardMemoryQuestion]
    }

    // The explanation-way questions alone, beside the voice, which never waits.
    public static var explainQuestions: [String: Any] {
        Dictionary(uniqueKeysWithValues: explainWayQuestions.map { ($0.key.rawValue, $0.value as Any) })
    }

    /// With the spoken answer in the state (`voice_answer`).
    public static var postAnswerQuestions: [String: Any] {
        [Key.contextCoverage.rawValue: postAnswerContextCoverageQuestion,
         Key.answerInContext.rawValue: answerInContextQuestion,
         Key.needsWork.rawValue: needsWorkQuestion]
    }

    // MARK: Wording

    // Wording kept from the evaluated examples.

    static var requestIntelligibleQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Is the utterance an intelligible request or question a careful listener could act on?",
            "criteria": [
                "true": "A careful listener could act on it, even with filler, an accent, or a code-switched phrase in it",
                "false": "Fragments, word salad, a sentence that starts mid-way, or unrelated background speech",
            ],
        ]
    }

    /// While an offer is held, `answer_to_offer` names it. `edit` only with a caret or a document on screen.
    static func turnKindQuestion(_ context: QuestionContext) -> [String: Any] {
        var criteria = [
            TurnKind.respond.rawValue: "Asking a question about a subject, asking for an explanation or more detail, correcting or continuing what they said, or anything else the assistant should answer in conversation, including \"cancel that, I meant the other question\", where only their own sentence is taken back, and \"what does clause 4 actually require?\", which asks about the subject, not about the board. A request only to see or find something already on the board is show, not respond",
            TurnKind.control.rawValue: "Moving through steps or items (\"next\", \"go back\", \"start over\", \"continue\"), or telling the assistant to stop talking, wait or pause, with nothing else to answer",
            TurnKind.doWork.rawValue: "Asking for a thing to be made or changed, such as a file, a deck, a page, an app, code or a data file, or for other work beyond answering from the conversation and context: inspecting the project, looking up current or connected-system data, sending an agent, or telling a background task to do more, change course, stop or cancel. Telling, explaining or outlining something in conversation is respond",
            TurnKind.show.rawValue: "Asking to see, find, bring up, go back to or focus on something already on the board (an island, a block, a diagram, a drawing), in any phrasing and any language, such as \"can you see the diagram you made?\", \"where is the overview island?\", \"bring up that table\", \"show me that diagram again\", \"put that in focus\", \"go back to the overview\". The person wants to look at what is already there, not get a new or longer answer. When the turn ends by asking to see something on the board, it is show, even after an earlier question in the same turn",
            TurnKind.noise.rawValue: "Speech not meant for the assistant: background speech, speech to someone else, filler such as \"um\", a fragment, or the assistant's own voice heard back. Anything said to the assistant, including a short \"yes\", \"ok\" or \"thanks\", is never noise",
            // Offered on every turn: the assistant's question may be a spoken one no offer records.
            TurnKind.answerToOffer.rawValue: "Answering the question the assistant asked at the end of its last turn in recent_conversation: yes or no, naming one of the options it gave, or giving the detail it asked for. Only when that last turn asked something",
        ]
        criteria[TurnKind.document.rawValue] = "Asking to create a document to write together (a brief before sending an agent, a note, a blog post, an editable component), or to start working on one already on the board, such as \"let's create a brief before sending an agent out\", \"start a note\", \"let's work on this brief\". Asking to write a brief, note, blog post or tweet is document, including \"let's write a blog post about X\", \"draft a tweet about Y\" and \"help me write a post\"; sending an agent straight away is do_work. Asking Bicycle to keep a note of something or keep track of what is said or agreed is document, such as \"keep a note of this\", \"this is the right way to do it, keep a note of it\", \"keep track of everything\", \"start a notepad\" and, when no notepad is on the board, \"note that down\"."
        if context.hasPendingOffer {
            criteria[TurnKind.answerToOffer.rawValue] = "Replying to the question Bicycle just asked (pending_offer.canvas_asked): yes or no, such as \"yes\", \"sure, do it\", \"no thanks\", or giving the detail it asked for"
        }
        if !context.pendingChoices.isEmpty {
            criteria[TurnKind.answerToOffer.rawValue] = "Answering the question Bicycle just asked by naming one of its options (pending_offer.canvas_asked), or yes or no to it"
        }
        if context.caretActive || context.editableOnScreen {
            criteria[TurnKind.edit.rawValue] = "Explicit requests like \"can you add that to the note\", \"put what we discussed in the brief\", and \"update the note\" are edit, even without a text caret. Giving words to put into the document open for writing (a block with the text caret, the highlighted words, or a part the person names), or telling Bicycle how to change a part of it, such as \"the newest edit wins\", \"make this a list\", \"in the summary, add the filing deadline\", \"change that to the last five years\". A question about the subject is respond, even while a document is open."
        }
        // change_map is not offered: the presenting skill owns PR turns and names its map via `target`.
        if let document = context.writingDocument {
            criteria[TurnKind.edit.rawValue, default: ""] += " The person is currently writing \(document). Subsequent additions and constraints, including short phrases such as 'only cases after 2020', 'also include sources', and 'make that a list', update this document; they are not noise or requests for a spoken explanation. Genuine questions about the subject remain respond. Sending the reviewed or updated brief is do_work."
        }
        return [
            "type": "choice",
            "instructions": "What is the person doing in this turn, read with the recent conversation and the board?",
            "criteria": criteria,
        ]
    }

    // With `url_known` and `best_route` it decides whether Canvas opens a browser tab.
    static var wantsWebsiteQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person want to use a specific website or web page on the internet, for example to view or play a video, read a page, or use a site?",
            "criteria": [
                "true": "They want to go to, view, play, read or use something that is on a website or web page",
                "false": "Anything else: a question to answer in conversation, work on their project or files, making something new, or a control of what Bicycle is doing",
            ],
        ]
    }

    static var urlKnownQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Can the URL of the page the person wants be known from their words: a link they gave, a site's address, or the site's own search page for their words?",
            "criteria": [
                "true": "A link they gave, a site they named whose address is known, or a site they named whose own search page can be filled with their words",
                "false": "No site or page can be told from the words, or finding it needs research first",
            ],
        ]
    }

    /// General terms only, no list of sites or words.
    static var bestRouteQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "What is the best way to do what the person asked: open one web page for them to look at, act on a website for them (clicking, typing, filling in or moving through pages), or do the work in the background with no browser (an agent harness such as Codex or Claude Code)?",
            "criteria": [
                BestRoute.openPage.rawValue: "Opening one address does the whole job: the person wants to see, read, watch or start from a page, a video, a site or a site's search results, and once that page is open there is nothing more to do for them",
                BestRoute.operatePage.rawValue: "The job is done on a website but needs more than opening one address: finding and following links, clicking buttons, typing into fields, filling in or submitting a form, signing in, or several steps across pages, including on a site tab already on the board",
                BestRoute.backgroundWork.rawValue: "No browser is needed: making something new (for example code, a document or a video), research across many sources, or long work with many steps that is not done on one website",
            ],
        ]
    }

    /// With a large PR and no map asked for, the review goes to an agent and Canvas offers the map too.
    static func reviewsPullRequestQuestion(_ pullRequest: String) -> [String: Any] {
        [
            "type": "noul",
            "instructions": "The conversation names \(pullRequest). Is the person asking to review, understand or look over what it changes?",
            "criteria": [
                "true": "Asking for a review of it, what it changes, whether it is safe to merge, or to look over it, such as \"can you help me review this PR?\", \"what does this PR do?\"",
                "false": "Anything else, including other work on it such as merging it, fixing it or replying to its comments",
            ],
        ]
    }

    /// Without it, "I don't like this" after a walk replayed the gist and the walk.
    static var explanationFeedbackQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "An explanation island is on the board, and Bicycle may have just explained or walked through it. Is the person reacting to that explanation itself, saying they do not like it, do not follow it, or find it unclear, rather than asking a new question?",
            "criteria": [
                "true": "A reaction to the explanation, such as \"I don't like this\", \"I don't understand\", \"this makes no sense\", \"that was confusing\", \"too technical\", \"what?\", even when the words came through broken",
                "false": "A new question, a request to see, walk or change something, a yes or no, or praise",
            ],
        ]
    }

    static var controlKindQuestionAll: [String: Any] {
        [
            "type": "choice",
            "instructions": "Is the person moving through steps or controlling what Bicycle is doing, and which control? Pick none when they are not.",
            "criteria": [
                ControlKind.next.rawValue: "The next step or item, such as \"next\", \"the next bug\", \"next slide\", \"what's after that\"",
                ControlKind.back.rawValue: "The previous step or item, such as \"go back one\", \"the one before\", \"previous slide\"",
                ControlKind.goto.rawValue: "A particular step or item by number or name, such as \"step three\", \"the cache one\", \"go to slide 3\"",
                ControlKind.startOver.rawValue: "Back to the first step, such as \"start over\", \"from the top\", \"back to the first slide\"",
                ControlKind.resume.rawValue: "Carry on from where it paused, such as \"continue\", \"keep going\"",
                ControlKind.pause.rawValue: "Wait or pause without ending anything, such as \"hold on\", \"wait\"",
                ControlKind.stop.rawValue: "Stop talking or stop the walk, such as \"stop\", \"that's enough\". A background task is stopped through task_action, not here",
                ControlKind.undo.rawValue: "Taking back the last change to the document, such as \"undo that\", \"put it back\".",
                ControlKind.doneWriting.rawValue: "Saying they have finished working on the document, such as \"done with the brief\", \"that's it for the note\".",
                ControlKind.maximize.rawValue: "Making one window or island fill the screen, such as \"maximize that window\", \"make it full screen\", \"blow up the search window\".",
                ControlKind.restore.rawValue: "Going back from a window that fills the screen to the whole board, such as \"restore it\", \"make it small again\", \"back to the canvas\".",
                ControlKind.startServer.rawValue: "Starting or restarting a preview's server, such as \"restart the server\", \"the preview isn't loading, start it again\", \"start the onboarding mockup\", \"the dev server crashed, bring it back\".",
                ControlKind.stopServer.rawValue: "Stopping a preview's server, such as \"stop the dev server\", \"shut the server down\", \"stop serving the mockup\".",
                ControlKind.pressButton.rawValue: "Pressing a button shown on an island, such as \"retry\", \"check again\", \"download Node.js\", \"apply the comments\", or \"yes, apply them\" when an island offers to apply comments.",
                ControlKind.present.rawValue: "Presenting a slide deck that is on the board, such as \"present this\", \"show it as a presentation\", \"present the deck full screen\".",
                ControlKind.exitPresent.rawValue: "Stopping a slide presentation and going back to the deck, such as \"stop presenting\", \"exit the presentation\".",
                ControlKind.none.rawValue: "Not a control: a question, a request for work, or a request to see or make something new.",
            ],
        ]
    }

    static func walkRootQuestion(_ walks: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Which of the person's step-by-step walks does a control like \"next\" or \"go back\" mean? Read it against the walks listed here and the recent conversation: \"the next bug\" means the walk over the bugs even when a later walk was started.",
            "criteria": options(walks, none: "No walk is named; the one last shown is meant, or this is not a control"),
        ]
    }

    static func gotoStepQuestion(_ steps: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Which step of the current walk does the person name, by number or by what it shows? The steps are listed in order.",
            "criteria": options(steps.enumerated().map {
                Option(key: $0.element.key, label: "Step \($0.offset + 1): \($0.element.label)")
            }, none: "No step is named"),
        ]
    }

    static func openTaskQuestion(_ tasks: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Is this utterance about one of the background tasks listed here (each is the request an agent is working on now, or a brief on the board not yet sent): a yes to it, more detail for it, something to add to or change in what it is making (\"can you add more information on that?\", \"put the waves in it too\"), a correction, or a request to cancel or stop it? Read with the recent conversation and what the person was pointing at.",
            "criteria": options(tasks, none: "The utterance is not about any open task, or it asks for new, separate work"),
        ]
    }

    // No subtasks; each utterance is an instruction and its goal is a task.
    static func whichTaskQuestion(_ tasks: [Option]) -> [String: Any] {
        var criteria = Dictionary(tasks.filter { $0.key != noneKey && $0.key != newTaskKey }
            .map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        criteria[newTaskKey] = "It starts a piece of work that fits none of these tasks"
        criteria[noneKey] = "A plain question, chat, or thinking aloud that is not work on any task"
        return [
            "type": "choice",
            "instructions": "Which of the person's tasks does this utterance belong to? A task is a goal the person is working on; each option gives its label and its latest instructions. Read with the recent conversation. A correction or restatement of the person's latest instruction (\"no, I meant…\", \"actually…\", \"no, I want you to…\") belongs to the same task as that instruction.",
            "criteria": criteria,
        ]
    }

    public static let newTaskKey = "new"

    // `reroute` is its own level. Eval set ~/canvas-course/round-a-jev-eval-2026-11-30/.
    static var taskActionQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "What does the utterance do to the open task it is about?",
            "criteria": [
                TaskAction.new.rawValue: "Nothing to an open task: it is new, separate work, including sending the same request to another agent as well or asking again",
                TaskAction.confirm.rawValue: "Says yes to what the task asked or proposed, such as \"yes, push it\", \"go ahead\"",
                TaskAction.refine.rawValue: "The same piece of work said more precisely, a correction, something to add to what it is making, or an instruction to it, such as \"only flights before noon\", \"don't touch the tests\", \"add more information on that\"",
                TaskAction.cancel.rawValue: "Drops the agent's task, so nobody does it, such as \"cancel the agent\", \"forget the hotel search\", \"never mind the research\"",
                TaskAction.reroute.rawValue: "Moves the task to another agent, model or route, which does it instead, such as \"send it to Opus instead\", \"have Codex do it\"",
                TaskAction.stop.rawValue: "Halts the running agent without dropping its task, such as \"stop the Opus one\", \"hold off on the emails\", \"pause the agent\"",
            ],
        ]
    }

    static var taskSpecifiedQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Read with the recent conversation, does the utterance say what the work should find out or do — a question to answer, a topic to look into, or a change to make — concrete enough for an agent to start? A plain question about the project is a stated task: answering it is the work. Answer false only when the person asks for an agent, names a model or route, or trails off before the subject. A pointer such as \"that\" or \"it\" counts as stated when the conversation just before names the topic it points to.",
            "criteria": [
                "true": "The work is stated, in this utterance or unambiguously in the conversation just before it. This includes a plain question about the project, such as \"do we have an onboarding screen?\", \"where is the token refreshed?\", \"how does the pipeline handle a barge-in?\", and \"dig into that\" when the previous turns name the topic",
                "false": "Only an agent, model, or route is named (\"dispatch a survey agent\", \"send an Opus agent\"), or the request trails off before saying what to look into (\"can you check the…\"), or a pointer like \"that\" or \"this code\" has nothing before it to point to",
            ],
        ]
    }

    /// A request said in breaths is waited on, not sent half-said.
    static var requestFinishedQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Has the person finished stating the request, or did they trail off or is more clearly coming?",
            "criteria": [
                "true": "The request is complete as said: it ends on a finished thought, even if it is short",
                "false": "It ends mid-list, on a lead-in such as \"especially\" or \"and also\", or on an unfinished clause, so more is clearly coming",
            ],
        ]
    }

    /// Whether the brief opens for review before sending. About size; `request_finished` is about timing.
    static var detailedBriefQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Using the board, the project and the conversation: is the person asking to send work to a background agent AND trying to build a big, detailed prompt for it (many parts, constraints, context or decisions they will want to shape), as opposed to a quick, self-contained request the agent can act on as said (e.g. 'send an email to Priya saying I'm late', 'find me flights from Mumbai to Delhi tomorrow', 'check whether the contract mentions a renewal date')?",
            "criteria": [
                "true": "Work for a background agent, and the person is building a big, detailed prompt for it: many parts, constraints, context or decisions they will want to shape",
                "false": "Not work for an agent, or a quick, self-contained request the agent can act on as said",
            ],
        ]
    }

    // Making or changing a thing needs work; explaining in conversation does not.
    // Read by `Decide.newWork` against `needsWorkOffer` and `needsWork`.
    static var needsWorkQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person ask for a thing to be made or changed, such as a file, a document, a deck, a page, an app, code or a data file, or for other work beyond answering from the supplied context, such as inspecting the project, looking up current, web or connected-system data, or taking an external action?",
            "criteria": [
                "true": "The person asks for a thing to be made or changed (a file, a document, a deck, a page, an app, code, a data file), including building or showing it running on the board, or asks for the project to be inspected, for current, web or connected-system data, or for an external action",
                "false": "The person asks to be told, explained or shown an outline of something in conversation, and the supplied context is enough to answer, or the request is only editing the document open for writing, or a quick sketch of an idea",
            ],
        ]
    }

    static func targetQuestion(_ places: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Does the person refer to something already on the board, such as \"the diagram\", \"the overview\", \"that table\", \"this one\"? Pick the island or whiteboard that holds it, read from what each place listed here holds.",
            "criteria": options(places, none: "The person refers to nothing on the board, or to something not listed here").merging(
                [newIslandKey: "The person asks for a new, separate island for the answer, even with something selected, such as \"make a new island comparing these\""],
                uniquingKeysWith: { first, _ in first }),
        ]
    }

    // What the board already holds is shown there, not answered on a new island.
    /// Reads what places hold, not the words, so it works in any language.
    static func thingOnBoardQuestion(_ places: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Is the thing the person wants (to see, to be answered, or to act on) already on the board, in one of the places listed here, read with the board's content in the context? It can be an answer, a preview of a page, an island, a diagram or a document. Pick the island or whiteboard that holds it, read from what each place holds. In any language.",
            "criteria": options(places, none: "Nothing on the board is the thing the person wants: a different subject, a new drawing, or a new, separate island they ask for. A question that goes further into what a place already holds picks that place"),
        ]
    }

    /// Without it, a question about project history was answered from the board.
    static var answerSourceQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "Where does the answer to the person's request come from?",
            "criteria": [
                AnswerSource.model.rawValue: "General knowledge a capable assistant already has and that does not change over time, such as what a hash map is or how HTTP works",
                AnswerSource.context.rawValue: "What is already in the conversation, on the board, or in the notes retrieved for this turn",
                AnswerSource.outside.rawValue: "Something that must be fetched or checked: the project's files, git history, live or connected data, the web, or anything that changes over time, such as the latest changes or the current state of something",
            ],
        ]
    }

    /// Asked with `which_part` once a show turn chose an island.
    static var namesPartQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person name a particular part of this island, such as a diagram, table, list, image or section, or its content?",
            "criteria": [
                "true": "The person names one part of the island, by its kind (the diagram, the table, the picture) or by what it says",
                "false": "The person asks for the island as a whole, or names no part of it",
            ],
        ]
    }

    /// No whole-island option and no `none`: `names_part` says whether a part was named.
    static func whichPartQuestion(_ parts: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "The island is already chosen. Which part of it does the person want to see?",
            "criteria": Dictionary(parts.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first }),
        ]
    }

    static func editPartQuestion(_ parts: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "A document is open for writing. Which part of it do the person's words go into or change?",
            "criteria": Dictionary(parts.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first }),
        ]
    }

    static func documentKindQuestion(_ kinds: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "If the person asks to create a document to write together, or to work on one, which kind of document is it?",
            "criteria": options(kinds, none: "The person asks for no document, or for a kind not listed here"),
        ]
    }

    /// Bicycle asked `asked` last, with a recommended answer.
    static func agentRunMoveQuestion(asked: String?) -> [String: Any] {
        var instructions = "Bicycle is preparing a piece of work with the person before an agent does it. It asks"
            + " questions one at a time, each with a recommended answer, and sends nothing before the person says go."
            + " What does the person do in this turn?"
        if let asked { instructions += " The question Bicycle asked last: \(asked)" }
        return [
            "type": "choice",
            "instructions": instructions,
            "criteria": [
                AgentRunMove.answer.rawValue: "Answers a question Bicycle asked: yes or no to its recommendation, a short \"sure\" or \"sounds good\", picking an option, or giving their own answer",
                AgentRunMove.go.rawValue: "Tells Bicycle to send the work to the agent now, even with questions still open, such as \"go\", \"go ahead\", \"send it\", \"send the brief\", \"ship it\", \"start it\", \"build it\", \"implement it\", \"go with your picks\"",
                AgentRunMove.explainBack.rawValue: "Says back in their own words what the work will do, after Bicycle asked them to put it in one sentence",
                AgentRunMove.stressTest.rawValue: "Asks Bicycle to question the plan harder, such as \"stress-test my plan\", \"grill me\", \"ask me everything\", \"poke holes in it\"",
                AgentRunMove.park.rawValue: "Cannot or will not answer the question now, such as \"I don't know yet\", \"ask me later\", \"skip that one\", \"park it\"",
                AgentRunMove.aside.rawValue: "Asks about the question or raises another idea instead of answering it, such as \"why?\", \"why not ask which branch first?\", \"what about tests?\". Not a request to see something, and not a check that Bicycle follows",
                AgentRunMove.show.rawValue: "Asks to see something about the work: how a screen or the UI will look, the flow or the steps, such as \"show me what it looks like\", \"draw the flow\", \"what will the screen look like?\"",
                AgentRunMove.checkIn.rawValue: "Checks that Bicycle follows them, with nothing new to answer, such as \"do you understand?\", \"you got it?\", \"are you with me?\"",
                AgentRunMove.adds.rawValue: "Adds to or changes what the work should do, without answering the question, such as \"also make it work for the video button\"",
                AgentRunMove.cancel.rawValue: "Drops the work, such as \"forget it\", \"never mind\", \"cancel that\"",
                AgentRunMove.other.rawValue: "Anything else: a question about another subject, small talk, or noise",
            ],
        ]
    }

    static func answersQuestionQuestion(_ questions: [Option], about: String = "the work") -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Bicycle asked the person questions about \(about), each with a recommended answer. Which question does the person's reply answer? A bare yes or no answers the question Bicycle asked last. A reply that says again, or changes, the answer of a question already answered answers that question.",
            "criteria": options(questions, none: "The reply answers none of the questions"),
        ]
    }

    // The owner's words. Do not reword.
    static var agentCanStartQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Could an agent start this now without a decision only the person can make?",
            "criteria": [
                "true": "The request says what to build. Any choice left is one an agent can make and state.",
                "false": "Some choice only the person can make is still open: what it is for, who it serves, which of several directions.",
            ],
        ]
    }

    static func brainstormMoveQuestion(asked: String?, phase: String?) -> [String: Any] {
        var instructions = "Bicycle is working out with the person what to build, before anything is built. It asks"
            + " questions one at a time, each with a recommended answer, then writes a design doc for the person to"
            + " approve. What does the person do in this turn?"
        if let phase { instructions += " The brainstorm is at: \(phase)." }
        if let asked { instructions += " Bicycle asked last: \(asked)" }
        return [
            "type": "choice",
            "instructions": instructions,
            "criteria": [
                BrainstormMove.answer.rawValue: "Answers what Bicycle asked: yes or no to its recommendation, a short \"sure\" or \"sounds good\", picking an option or an approach, saying why, or giving their own answer",
                BrainstormMove.approve.rawValue: "Explicitly approves the written design doc, such as \"I approve the design doc\", \"approve it\", \"the doc is approved\". A \"yes\", \"sounds good\" or \"looks fine\" is not this",
                BrainstormMove.send.rawValue: "Tells Bicycle to send the work to an agent now, even with questions still open, such as \"send it\", \"send the brief\", \"build it\", \"implement it\", \"just one-shot it\", \"skip the questions and build it\"",
                BrainstormMove.go.rawValue: "Tells Bicycle to go on with its recommendations for the questions still open and move on, as the card's Go with these button does, such as \"yes, go with this\", \"go with these\", \"go with your picks\". Not a request to send the work to an agent now",
                BrainstormMove.park.rawValue: "Cannot or will not answer the question now, such as \"I don't know yet\", \"ask me later\", \"skip that one\"",
                BrainstormMove.aside.rawValue: "Asks about the question or raises another idea instead of answering it, such as \"why?\", \"why not ask which branch first?\", \"what about tests?\". Not a request to see something, and not a check that Bicycle follows",
                BrainstormMove.show.rawValue: "Asks to see something about what is being designed: how a screen or the UI will look, the flow or the steps, such as \"show me what it looks like\", \"draw the flow\", \"what will the screen look like?\"",
                BrainstormMove.checkIn.rawValue: "Checks that Bicycle follows them, with nothing new to answer, such as \"do you understand?\", \"you got it?\", \"are you with me?\"",
                BrainstormMove.adds.rawValue: "Adds to or changes what they want, without answering the question, such as \"also it should work offline\"",
                BrainstormMove.stressTest.rawValue: "Asks Bicycle to question harder, such as \"grill me\", \"stress-test this\", \"ask me everything\"",
                BrainstormMove.cancel.rawValue: "Drops the brainstorm, such as \"forget it\", \"never mind\", \"cancel that\"",
                BrainstormMove.other.rawValue: "Anything else: a question about another subject, small talk, or noise",
            ],
        ]
    }

    static func brainstormPickQuestion(_ picks: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Bicycle showed the person named options or approaches. Which one does the person's reply pick?",
            "criteria": options(picks, none: "The reply picks none of them"),
        ]
    }

    /// One literal question; Decide's rules choose the step from it.
    static func decideMoveQuestion(asked: String?, phase: String?) -> [String: Any] {
        var instructions = "Bicycle is helping the person pick one of two or three options, A, B or C. It shows a small"
            + " case, ranked criteria, a side by side table and one recommendation. The person picks. What does the"
            + " person do in this turn?"
        if let phase { instructions += " The decision is at: \(phase)." }
        if let asked { instructions += " Bicycle asked last: \(asked)" }
        return [
            "type": "choice",
            "instructions": instructions,
            "criteria": [
                DecideMove.pick.rawValue: "Picks one option by its letter or its name, such as \"let's go with B\", \"I'll take the cache\"",
                DecideMove.takeRecommendation.rawValue: "Accepts what Bicycle recommended or proposed last: the ranked criteria, or the recommended option, such as \"yes\", \"sounds right\", \"do what you recommend\"",
                DecideMove.runOptions.rawValue: "Agrees to run the options, or asks to test or measure them first, such as \"run them\", \"try each one\", \"measure it first\"",
                DecideMove.changeCriteria.rawValue: "Changes what matters or its order, such as \"cost matters more than speed\", \"add latency\", \"drop effort\"",
                DecideMove.whatIf.rawValue: "Asks what happens when a number of the case changes, or where the answer changes, such as \"what if it's 20k writes?\", \"where does it flip?\"",
                DecideMove.evidence.rawValue: "Asks for the evidence or the sources behind the criteria or the numbers",
                DecideMove.forCustomer.rawValue: "Asks for a version to give a customer or someone outside the project",
                DecideMove.deeper.rawValue: "Asks to go deeper or for more, without naming what",
                DecideMove.handOff.rawValue: "Asks to hand the decision or a part of it to something else: an agent to build the pick, an explanation of a term, a read of a paper or page, or how the code is built",
                DecideMove.cancel.rawValue: "Drops the decision, such as \"forget it\", \"never mind\"",
                DecideMove.other.rawValue: "Anything else: a question about another subject, small talk, or noise",
            ],
        ]
    }

    static func decidePickQuestion(_ options: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Bicycle showed the person options to pick from. Which option does the person's reply pick?",
            "criteria": self.options(options, none: "The reply picks none of them"),
        ]
    }

    /// Asked beside the move question: a reply can answer and say to wait at once.
    static var saysWaitQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Bicycle is asking the person questions one at a time before any work is sent. Does the person tell Bicycle to stop and wait for now?",
            "criteria": [
                "true": "They say to stop or wait for now, in their own words or in the answer they picked, such as \"No, stop until the app's code is in this folder\", \"wait\", \"hold on, not now\", \"let's pause here\"",
                "false": "They answer, ask something, or say to go on, with nothing that says to stop or wait now. Dropping the work for good, such as \"forget it\" or \"cancel\", is not waiting",
            ],
        ]
    }

    // The instruction is the owner's wording. Readiness ("are we ready?") is a question.
    static var personActQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "What does the person do: ask Bicycle to act, ask a question, give information, or answer a question?",
            "criteria": [
                PersonAct.act.rawValue: "Tells Bicycle to do something now, or says yes when Bicycle asked whether to do it: send or build the work, start or run something, approve, commit to one of the options Bicycle laid out, hand it off, or cancel. Such as \"send it\", \"go ahead and build it\", \"go with option B\", \"run the experiments\", \"yes, send it\". Asking whether something is ready or done is not this",
                PersonAct.ask.rawValue: "Asks a question, including whether something is ready, done or possible, such as \"are we ready for implementation?\", \"is it done?\", \"what does option B give up?\", \"can it work offline?\"",
                PersonAct.inform.rawValue: "Gives information, context or a preference without asking for anything, such as \"we use Postgres\", \"it should also work offline\"",
                PersonAct.answer.rawValue: "Answers a question Bicycle asked about the subject: a detail, a reason, or one of the answers on the card, without telling Bicycle to send, start or commit to anything",
            ],
        ]
    }

    // "option B, and send it" is one answer and one send. Decide, not Jev, stops the loop (J1).
    // `card` is the loop's state; this turn's reply is in `user_utterance`.
    static func enoughToStartQuestion(_ card: String) -> [String: Any] {
        [
            "type": "score",
            "instructions": "Bicycle is asking the person questions before it sends their work to a background agent."
                + " The card so far:\n" + card
                + "\nCould a capable engineer start this work now from what has been said and what is on the card,"
                + " without asking the person anything else?",
            "criteria": [
                "No: something that changes what gets built is still unknown, and only the person can say it",
                "Not yet: the main shape is known, but an open question would still change a large part of the work",
                "Yes, with small guesses: only details are open, and the recommended answers on the card would do for them",
                "Yes: everything that changes the work is known",
            ],
        ]
    }

    static var alsoSendsQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Bicycle is asking the person questions one at a time before any work is sent to an agent. Besides answering or picking, does the person also tell Bicycle to send the work to the agent now?",
            "criteria": [
                "true": "Along with the answer or pick, the reply also says to send, start or build the work now, such as \"option B, and send it\", \"yes, then go ahead and build it\"",
                "false": "The reply only answers or picks, or says nothing about sending the work now",
            ],
        ]
    }

    static var takesRecommendationQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person accept the answer Bicycle recommended for its question, rather than giving a different answer of their own?",
            "criteria": [
                "true": "Accepts the recommendation: yes, sure, sounds good, do that, your way, agreed",
                "false": "Gives a different answer, says no to the recommendation, or does not answer the question",
            ],
        ]
    }

    // The newest request, in context of the whole conversation. A follow-up
    // on the subject in play keeps its skill; a new subject picks again.
    static func skillQuestion(_ skills: [Option], pullRequest: String?, heldPack: String? = nil) -> [String: Any] {
        var criteria: [String: String] = [:]
        for skill in skills { criteria[skill.key] = skill.label }
        var instructions = "If Bicycle answers this turn on the board (an island or a background run), which "
            + "presentation skill fits the answer best? Judge the newest request, read in the context of the "
            + "whole conversation and the board. A follow-up on the subject already in play, such as \"show me "
            + "the code\", \"go deeper\" or \"how would I use this\", keeps the skill of that subject. Pick again "
            + "only when the request is about a new subject. Pick general when no other skill clearly fits."
        if let heldPack { instructions += " The board holds \(heldPack)." }
        if let pullRequest { instructions += " The conversation names \(pullRequest)." }
        return ["type": "choice", "instructions": instructions, "criteria": criteria]
    }

    /// One option per layer or offer, `next` (next way deeper), `answer_now`, `none` (something else).
    // `pack_layer` owns depth while a pack is held. Eval set ~/canvas-course/round-a-jev-eval-2026-11-30/.
    static func packLayerQuestion(_ heldPack: String, layers: [Option]) -> [String: Any] {
        var criteria = Dictionary(layers.map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        criteria["next"] = "Asks to go deeper or for more on the explanation in view, and names none of the other "
            + "options"
        criteria[packAnswerNowKey] = "Asks a question about this subject that a short direct answer settles, and "
            + "asks for no deeper layer and no walk"
        criteria[noneKey] = "Is about something else: another subject, or work on the person's own project"
        return [
            "type": "choice",
            "instructions": "The board holds \(heldPack). Which of these ways into that subject does the person ask for?",
            "criteria": criteria,
        ]
    }

    // Asks what the person wants done, not what Bicycle should do (J1); `Decide.WhichActionRanker` drops
    // inapplicable actions and rescales. No eval set.
    static func whichActionQuestion(_ actions: [Option], liveLoop: String? = nil) -> [String: Any] {
        var criteria: [String: String] = [:]
        for action in actions { criteria[action.key] = action.label }
        var instructions = "What does the person want Bicycle to do with this turn? A request to build, add,"
            + " change or fix something is a request for that work, also when it is said as a question or a"
            + " wish, such as \"May I…?\", \"Can we…?\" or \"I should be able to…\"."
        if let liveLoop {
            instructions += " Bicycle is in the middle of \(liveLoop): a request to send, implement or build what"
                + " it has worked out, such as \"send this\" or \"implement this\", is part of it, not new work."
        }
        return [
            "type": "choice",
            "instructions": instructions,
            "criteria": criteria,
        ]
    }

    /// One literal question (J1): `which_action` is one distribution, so a second request in the same turn needs its own probability.
    static var alsoBackgroundWorkQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Besides what Bicycle does now, does the person also ask for an agent to work on something in the background?",
            "criteria": [
                "true": "The person makes a second request, beside the main one, for work to be done in the background, such as finding out, checking or building something",
                "false": "The person makes one request, or every request is answered or shown now",
            ],
        ]
    }

    /// One literal question (J1): what the person says, not whether to remove anything.
    static var removesImageQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "A document on the board holds one or more images. Does the person ask to take an image, picture, photo or screenshot out of the document?",
            "criteria": [
                "true": "The person asks to remove, delete, drop or take out an image, picture, photo or screenshot",
                "false": "The person asks for anything else, including a change to the text, or to add or show an image",
            ],
        ]
    }

    /// One literal question (J1): which changed case the person names.
    static func whatIfCaseQuestion(_ cases: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "The example on the board's explanation island has these stored what-if cases. Does the person ask about one of them, the same change to the example?",
            "criteria": options(cases, none: "The person asks about no stored case: another change, or no change at all"),
        ]
    }

    /// One literal question (J1).
    static var sourceQuestionQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "A paper, document or code change is held on the board as the source. What does the person ask about it?",
            "criteria": [
                "overview": "The whole source: what it is about, a summary, help understanding it as a whole",
                "verdict": "Whether it can be trusted: is it correct, safe, tested, or ready to merge or ship",
                "part": "One part they name: a section, figure, table, file, function or change in it, or a thing it contains, such as a model, method, dataset or term",
                "deeper": "More of it than was said so far: the next, deeper layer, more detail, keep going",
                "apply": "How to use or apply what it describes in their own case, project or setup",
                "other": "Anything else, or nothing about the source",
            ],
        ]
    }

    /// One literal question (J1).
    static var refersToDrawingQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "The whiteboard holds a drawing. Does the person's newest request point back to a drawing already on the whiteboard?",
            "criteria": [
                "true": "The request is about a drawing already there, for example by saying it, that, this one or the drawing",
                "false": "The request is about something else, or asks for something new to be drawn",
            ],
        ]
    }

    /// Names the reply field; a short reply with part of an option's words chooses that option.
    static func offerChoiceQuestion(_ choices: [Option]) -> [String: Any] {
        [
            "type": "choice",
            "instructions": "Bicycle just asked the person to pick one of these options (pending_offer.canvas_asked), and `user_utterance` is the reply. Which option does the reply choose? A short reply that says only part of an option, such as the place or the one word that sets it apart, chooses that option.",
            "criteria": options(choices, none: "The reply chooses none of the options: it declines, asks about something else or makes a new request"),
        ]
    }

    /// A walk is asked for in words, not inferred from the answer's shape; a request for an example
    /// or numbers is a walk too. One literal question.
    static var wantsWalkQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person ask to be shown it worked through: step by step, or with an example or numbers?",
            "criteria": [
                "true": "Asks to be walked through something in order, or to be shown a worked example or the numbers, such as 'walk me through it', 'step by step', 'show me an example of how to do X', 'try it with numbers'",
                "false": "Asks what something is, how it works, or to see it, with no example and no step by step, such as 'how does X work?', 'show me X', 'what is X?'",
            ],
        ]
    }

    /// Islands described by what they hold, the whiteboard when it has a drawing, and `not_on_board`.
    static func walkSubjectQuestion(_ places: [Option]) -> [String: Any] {
        var criteria = Dictionary(places.filter { $0.key != notOnBoardKey && $0.key != noneKey }
            .map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        // A new example is not on the board yet, so it must not name the island it would replay.
        criteria[notOnBoardKey] = "A topic, or a worked example of it, that is not on the board yet"
        return [
            "type": "choice",
            "instructions": "What does the person want to be taken through?",
            "criteria": criteria,
        ]
    }

    /// `walk_subject` picks a related island even for a topic the board only mentions; this tells them apart.
    static var subjectOnBoardQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Is the thing the person wants to be taken through already laid out as the main subject of one island on the board? An island that only mentions it in passing does not count.",
            "criteria": [
                "true": "One island on the board is about that thing as its main subject",
                "false": "No island is about that thing, or islands only mention it in passing",
            ],
        ]
    }

    /// Canvas asks only when the words fit two readings equally.
    static var oneReadingQuestion: [String: Any] {
        [
            "type": "score",
            "instructions": "Given the conversation and the board, how clearly can what the person wants be read?",
            "criteria": [
                "It cannot be told what the person is asking",
                "Two or more readings fit the words and the conversation equally well",
                "One reading is likely, and another is possible",
                "There is one clear reading",
            ],
        ]
    }

    public static let notOnBoardKey = "not_on_board"

    /// "Put it on a new island": no place, and not an amendment of the selection.
    public static let newIslandKey = "new_island"

    /// `thing_on_board` keeps it, so "none" is told apart from no answer.
    public static let noneKey = "none"

    /// Answered now, no deeper layer and no walk. Not a way into the pack: rules skip it like `none`.
    public static let packAnswerNowKey = "answer_now"

    public static let newSubjectKey = "new_subject"

    /// Where to put it, each island its own option; folds into `NamedPlace.island`. Wording is the eval draft's.
    /// Eval set ~/canvas-course/round-b-jev-eval-2026-11-30/place-cases.json.
    static func namedPlaceQuestion(_ islands: [Option]) -> [String: Any] {
        var criteria: [String: String] = [
            NamedPlace.none.rawValue: "The person names no place to put it. This includes naming only a kind of picture or format, such as a diagram, a flow or a table, with no place word. It also includes asking to see something where it already is, such as \"show me the onboarding island\" or \"go back to the map\", and asking a question about a picture that is already shown, such as \"why did it visit C first?\"",
            NamedPlace.whiteboard.rawValue: "The person names the whiteboard, the board or the canvas as the place to put it: a new answer, or a picture that is somewhere else now and should be shown, moved or drawn on the whiteboard, such as \"draw it on the board\", \"sketch it on the canvas\", \"do this on the whiteboard instead\"",
            // Asks for an explicit separate island, so plain "On an island, please" does not read as new.
            newIslandKey: "The person asks for an island, card or panel in addition to the ones already on the board: they say it must be new, separate, another, a second one or its own, such as \"put it on a separate island\", \"another island, please\", \"give me a separate card on side effects\". A plain request to put the answer on an island, such as \"answer on an island\", is not this",
        ]
        for island in islands where criteria[island.key] == nil {
            criteria[island.key] = "The person names this island as the place to put it, by its title or subject, or as \"that table\", \"this card\" or \"the X island\": " + island.label
        }
        return [
            "type": "choice",
            "instructions": "Does the person name where to put the answer or picture: the whiteboard, a new island, or one of the islands listed here?",
            "criteria": criteria,
        ]
    }

    /// Asked with the turn's other questions, before anything runs; each island is an
    /// option. Read on the island's probability at `Thresholds.sameAnswerCut` (`TurnRules.sameAnswerIsland`).
    static func sameAnswerQuestion(_ islands: [Option]) -> [String: Any] {
        var criteria = Dictionary(islands.map { ($0.key, "This island already holds the whole answer to the newest "
                                                    + "request: " + $0.label) },
                                  uniquingKeysWith: { first, _ in first })
        criteria[noneKey] = "No island here holds the whole answer to the newest request. This includes a request "
            + "for something an island does not hold yet, even on the same subject: a new fact, step, number, rule, "
            + "case or form"
        return [
            "type": "choice",
            "instructions": "Does the board already hold an island that answers this question?",
            "criteria": criteria,
        ]
    }

    /// Which place the request follows up on, or a new subject. Wording is the eval draft's.
    /// Eval set ~/canvas-course/round-b-jev-eval-2026-11-30/.
    static func followsUpQuestion(_ places: [Option]) -> [String: Any] {
        var criteria = Dictionary(places.filter { $0.key != noneKey && $0.key != notOnBoardKey }
            .map { ($0.key, $0.label) }, uniquingKeysWith: { first, _ in first })
        criteria[newSubjectKey] = "The request is about a subject that no place here holds, even one in the same field, such as a new question after \"different thing\" or \"separate question\""
        return [
            "type": "choice",
            "instructions": "Is the newest request a follow-up on what one of these places holds: it asks more about it, deeper into it, or about a part of it? Pick that place.",
            "criteria": criteria,
        ]
    }

    static var editModeQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "An editable document is available, with or without a caret. Are the person's words meant to go into the block as they said them, or do they say how to change it?",
            "criteria": [
                EditMode.dictate.rawValue: "The words themselves are the text. References to prior discussion, such as \"add that to the note\", are instruct, not dictate. Examples of dictate: \"Add: we cut review time in half\" or a sentence said as it should be written",
                EditMode.instruct.rawValue: "The words say how to change the text, such as \"make the second paragraph shorter\", \"give me three subject lines\"",
            ],
        ]
    }

    /// Read only on a document block edit; the person's own words about shape win.
    static var blockShapeQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "If the person's words go into or change a block of the document open for editing, what shape should that block take to be easiest to read at a glance? Read what the block holds and what the words add.",
            "criteria": [
                BlockShape.keep.rawValue: "The block's current shape already suits it, or this is not an edit",
                BlockShape.paragraph.rawValue: "One idea or a few connected sentences that read best as prose",
                BlockShape.list.rawValue: "Separate items, options, names or findings, with no order between them",
                BlockShape.steps.rawValue: "Things done or happening in order, such as a procedure, a plan or a sequence",
                BlockShape.table.rawValue: "Several things compared across the same attributes, such as options with cost and speed",
            ],
        ]
    }

    static var collaborateOnBoardQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person want to work something out together with the assistant on the whiteboard, laying out or changing a sketch of an idea, flow, or structure step by step, rather than hear an answer?",
            "criteria": [
                "true": "The person wants to think something through visually together, such as \"let's map out the onboarding flow\", \"help me sketch how these services talk\", or they are changing a sketch already on the whiteboard",
                "false": "The person wants an answer, an explanation, or work done, and a shared sketch is not what they are after",
            ],
        ]
    }

    public static var answerSizeQuestion: [String: Any] {
        [
            "type": "score",
            "instructions": "How much does a good answer to the person's request contain?",
            "criteria": [
                "A one-line answer: yes or no, a single fact, a name, or a number",
                "A short spoken answer of two or three sentences that makes one main point",
                "An answer with several separate parts, such as three or more steps, items, options, or files",
                "A structured answer, such as a comparison across several dimensions or a sequence of steps each with its own detail",
                "A reference-sized answer, such as a long list, a full plan, or many items with details, that a person would read rather than hear",
            ],
        ]
    }

    static var answerShapeQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "What form does a good answer to the person's request take?",
            "criteria": [
                AnswerShape.prose.rawValue: "One point or a few connected sentences",
                AnswerShape.list.rawValue: "Separate items, options, files, or findings",
                AnswerShape.process.rawValue: "A process with states that change over time, such as an algorithm, a pipeline, or a lifecycle, best followed one step at a time",
                AnswerShape.comparison.rawValue: "Several things set side by side across the same dimensions",
            ],
        ]
    }

    // Presentation questions; rules read `purpose` and `named_format`.

    static var purposeQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "What do the people who ask this question want to do with the answer?",
            "criteria": [
                Purpose.getOneFact.rawValue: "Get one fact or value",
                Purpose.openOrAct.rawValue: "Open or act on one or more items, such as tickets, files or links",
                Purpose.followProcess.rawValue: "Follow a process or algorithm step by step",
                Purpose.compareSelect.rawValue: "Compare options and select one",
                Purpose.understandConcept.rawValue: "Understand a concept or how something works",
                Purpose.seeThing.rawValue: "See the thing itself: a page, a screen, an image",
                Purpose.findOnBoard.rawValue: "Find something that is already on the board",
                Purpose.changeBoard.rawValue: "Change something that is on the board",
            ],
        ]
    }

    // The wording and examples are the owner's.
    static var drawingSpeechQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "The person is drawing on the whiteboard while speaking. What are these words doing?",
            "criteria": [
                DrawingSpeech.asksCanvasQuestion.rawValue:
                    "Asking Bicycle a question, such as \"is this right?\" or \"what happens if B fails?\"",
                DrawingSpeech.asksCanvasOpinion.rawValue:
                    "Asking Bicycle for its opinion, such as \"what do you think?\" or \"does this make sense?\"",
                DrawingSpeech.tellsCanvasToAct.rawValue:
                    "Telling Bicycle to do something, such as \"draw the rest\", \"stop\" or \"explain this\"",
                DrawingSpeech.thinkingAloud.rawValue:
                    "Thinking aloud while drawing, such as \"so this goes here… then…\"",
                DrawingSpeech.namingWhatIsDrawn.rawValue:
                    "Naming what is being drawn, such as \"this is the cache\"",
                DrawingSpeech.talkingToSomeoneElse.rawValue:
                    "Talking to someone else: another person in the room, or a phone call",
            ],
        ]
    }

    static var namedFormatQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "Did the person name a format for the answer? none if they did not.",
            "criteria": [
                // "flowchart" contains "chart": a chart plots numbers; a named diagram is a diagram.
                NamedFormat.chart.rawValue: "A chart or graph that plots numbers on axes, such as a line chart, a bar chart or a plot",
                NamedFormat.diagram.rawValue: "A diagram, or a drawing of the thing being discussed, including a named kind of diagram such as a flowchart, a sequence diagram or an architecture diagram, or \"can you draw it?\", \"draw that\" or \"sketch it out\"",
                NamedFormat.table.rawValue: "A table",
                NamedFormat.preview.rawValue: "A preview of a page, a screen or a file",
                NamedFormat.links.rawValue: "Links",
                NamedFormat.none.rawValue: "The person did not name a format",
            ],
        ]
    }

    static var explanationNeedQuestion: [String: Any] {
        [
            "type": "score",
            "instructions": "How much explanation does the person need before the answer makes sense?",
            "criteria": [
                "No explanation needed",
                "One definition",
                "Several definitions or one example",
                "A worked example or an explanation of a prerequisite",
                "A guided explanation before the answer makes sense",
            ],
        ]
    }

    static var exactValuesQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "The person needs exact numbers or values from the answer, not only the pattern.",
            "criteria": [
                "true": "The person needs the exact numbers or values",
                "false": "The pattern, the gist or a single fact is enough",
            ],
        ]
    }

    // Yes draws the real screen from code, no draws the steps. Read only by render_mockup (J4).
    static var fidelityQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person ask to render the real screen, to see exactly how it would look?",
            "criteria": [
                "true": "The person asks to render the screen, window or page, or to see exactly how it"
                    + " would look on screen",
                "false": "The person asks how something would look or work in general, what the steps are,"
                    + " or does not ask to render the screen itself",
            ],
        ]
    }

    // Writes only for a change request; questions, explanations, reviews are read-only.
    static var changesProjectQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "The person asks for a thing to be made, changed or deleted, such as a file, a document, a deck, a page, an app, code, a data file or a skill (reusable instructions for an agent).",
            "criteria": [
                "true": "The person asks for a thing to be made or changed: write or fix code, make or edit a file,"
                    + " a document, a deck, a page, an app, a data file or a skill (reusable instructions for an"
                    + " agent), delete something, or commit a change",
                "false": "The person asks a question, asks for an explanation, a review, a summary or a"
                    + " search, or asks to look at something without changing it",
            ],
        ]
    }

    static var needsImagesQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Seeing the things the answer is about would help the person:"
                + " what each one looks like matters to the answer.",
            "criteria": [
                "true": "The answer is about things a person recognises by sight, such as places, buildings,"
                    + " products, objects, people, animals, artworks or visual styles",
                "false": "The answer is about code, a process, numbers or an abstract idea, or a picture adds nothing",
            ],
        ]
    }

    // Explanation-way questions, read by `ExplainWay`.

    static func explainWayNoul(_ instructions: String, _ yes: String, _ no: String) -> [String: Any] {
        ["type": "noul", "instructions": instructions, "criteria": ["true": yes, "false": no]]
    }

    public static let explainWayKeys: [Key] = [.actsOnThings, .stateChanges, .branches, .actorsExchange, .timeOrder,
                                               .causalChain, .compares, .implement, .newcomer, .youCanChangeIt,
                                               .onDataStructure, .structureOnly, .handsOff, .namedStates,
                                               .tablesAndRelations, .dataPath, .fixedStages, .planVersusBuilt,
                                               .measuredNumbers, .namedPicture]

    public func addingExplainFacts(_ facts: JevAnswers) -> JevAnswers {
        var merged = self
        merged.actsOnThings = facts.actsOnThings
        merged.stateChanges = facts.stateChanges
        merged.branches = facts.branches
        merged.actorsExchange = facts.actorsExchange
        merged.timeOrder = facts.timeOrder
        merged.causalChain = facts.causalChain
        merged.compares = facts.compares
        merged.implement = facts.implement
        merged.newcomer = facts.newcomer
        merged.youCanChangeIt = facts.youCanChangeIt
        // The turn call's `on_data_structure` wins when it asked it.
        merged.onDataStructure = onDataStructure ?? facts.onDataStructure
        merged.structureOnly = structureOnly ?? facts.structureOnly
        merged.handsOff = handsOff ?? facts.handsOff
        merged.namedStates = namedStates ?? facts.namedStates
        merged.tablesAndRelations = tablesAndRelations ?? facts.tablesAndRelations
        merged.dataPath = dataPath ?? facts.dataPath
        merged.fixedStages = fixedStages ?? facts.fixedStages
        merged.planVersusBuilt = planVersusBuilt ?? facts.planVersusBuilt
        merged.measuredNumbers = measuredNumbers ?? facts.measuredNumbers
        // `named_picture` is kept as probabilities only; the turn call's wins when it asked it.
        let named = Key.namedPicture.rawValue
        if merged.probabilities[named] == nil, let scores = facts.probabilities[named] {
            merged.probabilities[named] = scores
        }
        return merged
    }

    static var explainWayQuestions: [Key: [String: Any]] {
        [
            .actsOnThings: explainWayNoul(
                "Does the process act on concrete things, such as nodes, items, goods or messages?",
                "The process moves, visits, changes or passes along concrete things, such as the nodes of a graph, items in a queue, goods or messages",
                "The process is about ideas, choices or stages, with no concrete things it acts on, or there is no process"),
            .stateChanges: explainWayNoul(
                "Does the state of those things change step by step?",
                "The things change state step by step, such as visited or not, moved from one place to another, or a value updated",
                "The things pass through unchanged, or there are no such things"),
            // Asks about the answer's shape: any process has some condition. Not yet measured.
            .branches: explainWayNoul(
                "Is the answer a set of decisions: checks whose results send the case down different paths, such as if/else tests, a decision tree, or a loop that tries again until it succeeds or gives up?",
                "The answer is the checks and where each result leads, such as which of several outcomes a case gets, or when to try again and when to stop",
                "No check chooses the path: one thing moves between named states when events happen; parties send each other messages in turn; work passes through fixed stages in the same order every time; one event causes the next; events are placed in time; or the question is which parts exist"),
            // Asks for named parties taking turns. Not yet measured.
            .actorsExchange: explainWayNoul(
                "Is the answer the messages that two or more named parties send back and forth to each other, in the order they are sent?",
                "Named parties take turns sending each other messages and the order of the messages is the point, such as a client and a server opening a TCP connection, a browser asking DNS servers for an address, or a buyer and a seller agreeing a price",
                "Data or work only moves one way through parts or stages, such as a request through a service's layers, rows through an ETL job or a build through CI; or one thing changes state; or the point is one party's own decisions, such as when a client tries again and when it stops; or the question is which parts exist"),
            .timeOrder: explainWayNoul(
                "Is the order in time the main point, such as dates or phases?",
                "The main point is when things happen, such as dates, eras, phases or a history",
                "Order matters only as the steps of a process, or not at all"),
            // Asks for the chain of causes itself, events or quantities. Not yet measured.
            .causalChain: explainWayNoul(
                "Is the answer a chain of causes: one event or change leads to the next, and the chain ends in an effect, such as a failure, a slowdown or a change in a price?",
                "Each link causes the next until the effect the person asks about, such as a full disk making writes fail and then requests time out, or a poor harvest raising prices and then lowering demand",
                "No link causes the next: an algorithm or procedure handles items step by step, such as a search that queues neighbours; checks choose between paths; parties send messages; or events are listed by when they happened, such as a minute-by-minute timeline"),
            .compares: explainWayNoul(
                "Does the person compare two or more variants?",
                "The person asks how two or more variants differ, such as BFS and DFS or two plans",
                "The person asks about one thing"),
            .implement: explainWayNoul(
                "Does the person want to build or code it?",
                "The person wants to write it as code or build it, such as \"how do I implement it?\" or \"show me the code\"",
                "The person wants to understand it, not build it"),
            .newcomer: explainWayNoul(
                "Is the person new to this idea?",
                "The person meets the idea for the first time, by their words or the conversation, such as \"what is…\" or \"I have never understood…\"",
                "The person already knows the idea and asks about a detail or a variant"),
            .youCanChangeIt: explainWayNoul(
                "If the person adds or removes an item or a connection in the example, does the result change?",
                "An algorithm or model whose output follows its input, such as a search on a graph, a sort or a rule set",
                "Facts that do not change with the drawing, such as history, a company's supply chain as it is, or definitions"),
            .onDataStructure: explainWayNoul(
                "Does the process run step by step over a data structure the person can see, such as a graph, tree, list, queue or array?",
                "The process works through a data structure, such as a search over the nodes of a graph or tree, a sort over an array, or items through a list or queue",
                "There is no such data structure, such as a protocol between actors, a business process, causes and effects, or a history"),
            .structureOnly: explainWayNoul(
                "Is the main point which parts exist and how they connect, with nothing moving through them step by step?",
                "The person asks what a system is made of and how its parts connect, such as \"show me the architecture\", \"what are the main components\" or \"how is this codebase laid out\"",
                "Something happens step by step, such as a request travelling, an algorithm running, messages being sent or a state changing"),
            .handsOff: explainWayNoul(
                "Do two or more roles each do their own steps and hand the work to each other?",
                "Several roles or teams each own some steps and pass the work on, such as developer, CI and reviewer in a release, or a swim diagram",
                "One actor does every step, or the parties only exchange messages without owning steps"),
            .namedStates: explainWayNoul(
                "Does one thing move between a few named states when events happen?",
                "One thing, such as a TCP socket, an order or a job, is in one named state at a time and events move it to another, such as LISTEN to ESTABLISHED, or placed to shipped",
                "There is no single thing with named states, such as data moving through a structure, messages between actors, or a list of components; or the answer is a decision, whose results, such as accept, retry or drop, are outcomes and not states the thing stays in"),
            // One literal question per way (J1). Not yet measured; no cut reads these.
            .tablesAndRelations: explainWayNoul(
                "Does the person ask which tables or record types hold the data and how they refer to each other?",
                "The person asks about stored data: the tables, collections or record types, their key fields, and which one points to which, such as customers, orders and order lines, or users, posts and comments",
                "The person asks how a process runs, how the parts of a system call each other, or where data travels; or no stored data is named"),
            .dataPath: explainWayNoul(
                "Does the person ask where a piece of data goes: where it enters, which parts read, change or store it, and where it ends up?",
                "The person follows one kind of data through a system, such as where a user's password goes after the login form, which services see a card number, or where an uploaded file is kept",
                "The person asks what the parts are, the order of messages between named parties, or how an algorithm works on a structure; or what each stage of a fixed series does to its input, such as a build's lint, test and package steps; or no data is followed"),
            // The pipeline's own question. Not yet measured.
            .fixedStages: explainWayNoul(
                "Does the answer pass data or work through a fixed series of stages in one direction, each stage doing its own step and handing the result to the next?",
                "Each stage changes or checks the data and hands it on, in the same order every time, such as an image that is resized, compressed and then uploaded, or a sentence that is split into tokens, embedded and then classified",
                "The path depends on checks; named parties send messages back and forth; roles or teams each own steps and hand work to each other; an algorithm visits the items of a data structure; one event causes the next; or the question is which parts exist, or who sees and stores one piece of data"),
            .planVersusBuilt: explainWayNoul(
                "Does the person ask how what was built differs from what was planned, specified or said?",
                "The person compares a plan, spec, ticket, design doc or what an agent said it did with the code or system that exists, such as \"did this PR do what the ticket asked?\" or \"what changed from the design?\"",
                "The person asks about one version only, or compares options that are both plans or both built things, such as BFS and DFS"),
            // Event start and end times go on a timeline, not a chart. Not yet measured.
            // `named_picture`: one literal choice with `none`, read on its option probability.
            .namedPicture: [
                "type": "choice",
                // `none` covers asking about an existing picture. Wording is the eval draft's.
                // Eval set ~/canvas-course/round-b-jev-eval-2026-11-30/picture-cases.json.
                "instructions": "Which kind of picture does the person ask to be shown, by name?",
                "criteria": [
                    NamedPicture.timeline.rawValue: "The person asks for a timeline",
                    NamedPicture.flowchart.rawValue: "The person asks for a flowchart (also said \"flow chart\")",
                    NamedPicture.sequence.rawValue: "The person asks for a sequence diagram",
                    NamedPicture.swimlane.rawValue: "The person asks for a swimlane diagram or swim lanes",
                    NamedPicture.stateMachine.rawValue: "The person asks for a state machine or a state diagram",
                    NamedPicture.chart.rawValue: "The person asks for a chart or a plot of numbers, such as a line chart or a bar chart; a flowchart is not a chart",
                    NamedPicture.dataFlow.rawValue: "The person asks for a data flow diagram (DFD), at any level",
                    NamedPicture.schema.rawValue: "The person asks for a database schema, an entity diagram or an ER diagram: the tables and how they relate",
                    NamedPicture.pipeline.rawValue: "The person asks for a pipeline diagram: stages one after another",
                    NamedPicture.table.rawValue: "The person asks for a table",
                    NamedPicture.map.rawValue: "The person asks for a map",
                    NamedPicture.otherPicture.rawValue: "The person asks by name for another kind of picture, such as an architecture diagram or a mind map",
                    NamedPicture.none.rawValue: "The person names no kind of picture to be shown: they ask a question, or ask to draw it or for a diagram without saying which kind. Also none when the word names something in their subject, or a picture or chart that already exists that they ask about, such as whether a diagram in a document is right, why a project timeline slipped or how to read a kind of chart",
                ],
            ],
            .measuredNumbers: explainWayNoul(
                "Do `recent_conversation` or `available_canvas_and_memory_context` hold measured numbers to plot on axes: one quantity measured at several values of something that varies?",
                "Numbers someone measured or recorded are there for one quantity at several inputs or times, to draw as a line or bars, such as p99 latency at batch sizes 1, 8 and 32, the loss at each training step, or sign-ups for each week",
                "No measured numbers are there, only one number is, or the numbers would have to be made up or estimated; or the numbers are the start and end times or durations of separate events, such as the calls in a trace, which are placed on a clock and not plotted"),
        ]
    }

    /// Worded for any question Canvas asked, not only sending an agent.
    static var acceptsPendingOfferQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Bicycle just asked the person a question (pending_offer.canvas_asked) about a request (pending_offer.held_request). Read the utterance as a reply to that question, against the offer, not on its own words: speech recognition often garbles a short reply. Does the person accept the offer?",
            "criteria": [
                "true": "The person agrees, including a garbled or partly negative-sounding consent such as \"No, go do that, look at the code\", \"yeah do it\", or \"sure, and tell me what went wrong\"",
                "false": "The person declines the offer, such as \"no thanks\", \"don't\", \"no, just tell me\", or \"not now\"",
            ],
        ]
    }

    static var contextCoverageQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "How completely can the available context answer the person's actual question without looking further in the project's files or sources? Judge the evidence itself, not the number of results or how confident anything sounds.",
            "criteria": [
                Coverage.complete.rawValue: "Enough for a useful, reliable answer",
                Coverage.partial.rawValue: "Can answer partly and name the limit",
                Coverage.insufficient.rawValue: "Cannot answer responsibly",
            ],
        ]
    }

    // Asked with every `context_coverage`, which reads partial on same-topic context lacking the rule asked about.
    static var answerInContextQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the available context state the specific fact or rule that answers the person's actual question, not only text on the same topic? One exception: a question about Bicycle itself, such as what it can see, what it remembers or what it said earlier in this conversation or on this board, counts as in context, because the conversation and the board in the state answer it. Judge every other question as above.",
            "criteria": [
                "true": "The context states the answer itself",
                "false": "The context is only about the same topic, or does not hold the answer",
            ],
        ]
    }

    static var postAnswerContextCoverageQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "Read the assistant's answer (voice_answer) against the person's question. Did the available context contain the facts that answer covers, so that no fresh project inspection is needed? Judge the evidence itself, not how confident the answer sounds.",
            "criteria": [
                Coverage.complete.rawValue: "The answer is fully supported by the context",
                Coverage.partial.rawValue: "Only part of the answer is supported; the rest needs more investigation",
                Coverage.insufficient.rawValue: "The context could not answer the question responsibly",
            ],
        ]
    }

    static var explicitBackgroundActionQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does the person explicitly ask Bicycle to inspect the project, change something, build something, or perform another action, beyond answering their question?",
            "criteria": [
                "true": "The person asks for concrete work or an external action, even if they also ask a question",
                "false": "The person only asks for an explanation or information",
            ],
        ]
    }

    static var postRecallContextCoverageQuestion: [String: Any] {
        [
            "type": "choice",
            "instructions": "After recall, does the available context contain the facts needed to answer the person's actual question reliably, without fresh project inspection? Judge the evidence itself, not the number of results or their retrieval score.",
            "criteria": [
                Coverage.complete.rawValue: "Enough evidence for a useful, reliable answer",
                Coverage.partial.rawValue: "Only part of the answer is supported; the missing part needs more investigation",
                Coverage.insufficient.rawValue: "The question cannot be answered responsibly from this context",
            ],
        ]
    }

    static var needsBoardMemoryQuestion: [String: Any] {
        [
            "type": "noul",
            "instructions": "Does answering need information from this board's documents or memory, beyond the conversation?",
            "criteria": [
                "true": "The request refers to project facts, earlier work, documents or notes that the conversation itself does not contain",
                "false": "Greetings, small talk, or anything the conversation already answers",
            ],
        ]
    }

    /// Keyed as listed, plus `none`.
    private static func options(_ options: [Option], none: String) -> [String: String] {
        var criteria = ["none": none]
        for option in options where option.key != "none" { criteria[option.key] = option.label }
        return criteria
    }
}

extension JevAnswers {
    /// The one reading of `person_act`, by option probability (J2, J3). `act` only at
    /// or above `cut`; otherwise the likeliest other option, so a split answer never acts. `nil`: unanswered.
    public func act(cut: Double) -> PersonAct? {
        guard let shares = probabilities[Key.personAct.rawValue], !shares.isEmpty else { return nil }
        if (shares[PersonAct.act.rawValue] ?? 0) >= cut { return .act }
        return PersonAct.allCases.filter { $0 != .act }.max { (shares[$0.rawValue] ?? 0) < (shares[$1.rawValue] ?? 0) }
    }
}

extension JevAnswers {
    // `named_place` and `task_action` are kept for the combined scores too.
    static let probabilityKeys: [Key] = [.target, .answerShape, .whichPart, .wantsWalk, .walkSubject, .subjectOnBoard,
                                         .oneReading, .thingOnBoard, .answerSource, .drawingSpeech, .whichTask,
                                         .namedPlace, .followsUp, .sameAnswer, .answerSize, .taskAction, .bestRoute, .skill, .packLayer, .continuesSubject,
                                         .agentRunMove, .answersQuestion, .takesRecommendation, .saysWait, .alsoSends,
                                         .enoughToStart,
                                         .agentCanStart,
                                         .brainstormMove, .brainstormPick, .decideMove, .decidePick, .personAct,
                                         .offerChoice, .whichAction, .whatIfCase, .sourceQuestion,
                                         // The fixed layers read these on their option probabilities.
                                         .turnKind, .controlKind,
                                         // `ExplainWay` reads the named kind's probability.
                                         .namedPicture]

    /// Full probabilities are kept for `presentationLine`.
    static let presentationKeys: [Key] = [.purpose, .namedFormat, .explanationNeed, .exactValues, .needsImages,
                                          .changesProject]

    /// e.g. `[canvas island-plan] jev presentation moment=final purpose=open_or_act@0.6 (…)`. `nil` when none was answered.
    public func presentationLine(_ moment: String) -> String? {
        guard purpose != nil || namedFormat != nil || explanationNeed != nil || exactValues != nil
                || needsImages != nil || changesProject != nil else { return nil }
        func listed(_ key: Key) -> String {
            guard let values = probabilities[key.rawValue], !values.isEmpty else { return "" }
            let parts = values.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .map { "\($0.key)=\(($0.value * 100).rounded() / 100)" }.joined(separator: " ")
            return " (\(parts))"
        }
        func choice<V: RawRepresentable<String>>(_ value: Choice<V>?) -> String {
            value.map { "\($0.value.rawValue)@\(($0.confidence * 100).rounded() / 100)" } ?? "unanswered"
        }
        let need = explanationNeed.map { "\(($0.score * 100).rounded() / 100)" } ?? "unanswered"
        let exact = exactValues.map { "\(($0 * 100).rounded() / 100)" } ?? "unanswered"
        let images = needsImages.map { "\(($0 * 100).rounded() / 100)" } ?? "unanswered"
        let changes = changesProject.map { "\(($0 * 100).rounded() / 100)" } ?? "unanswered"
        return "[canvas island-plan] jev presentation moment=\(moment)"
            + " purpose=\(choice(purpose))\(listed(.purpose))"
            + " named_format=\(choice(namedFormat))\(listed(.namedFormat))"
            + " explanation_need=\(need)\(listed(.explanationNeed))"
            + " exact_values=\(exact)\(listed(.exactValues))"
            + " needs_images=\(images)\(listed(.needsImages))"
            + " changes_project=\(changes)\(listed(.changesProject))"
    }

    /// What the author is told: purpose, named format, explanation need, exact values.
    public struct Presentation: Sendable, Equatable {
        public struct Share: Sendable, Equatable {
            public var purpose: Purpose
            public var share: Double

            public init(purpose: Purpose, share: Double) {
                self.purpose = purpose
                self.share = share
            }
        }

        /// Highest first. Empty when `purpose` was not answered.
        public var purposes: [Share]
        /// The format the person named. Only this is mandatory.
        public var namedFormat: Choice<NamedFormat>?
        /// A format Decide chose for the answer; a suggestion to the author, never checked. Set by Decide, never Jev.
        public var suggestedFormat: NamedFormat? = nil
        /// 0 to 4.
        public var explanationNeed: Double?
        public var exactValues: Double?
        /// 0 to 1.
        public var needsImages: Double?
        /// 0 to 1. The lookup run is read-only unless it reaches `changesProjectCut`.
        public var changesProject: Double? = nil
        /// A build brief sent from a loop's card: the run may write whatever `changes_project` read. Set by Decide, never Jev.
        public var approvedBuild: Bool = false
        /// Resolved to a skill at dispatch. `nil`: Jev did not answer.
        public var skill: Choice<String>?
        /// The general plan's subject when the turn answers now and sends an agent deeper; island and run
        /// fill the same plan.
        public var twoWay: String? = nil
        /// `quick` or `full`, from `explanation_need` and `wants_walk`.
        public var depth: String? = nil
        /// The sections the author writes on this island, all mandatory. `nil` writes the first pass.
        public var sections: [String]? = nil
        /// The whiteboard surface id this island is the companion of: one pass, no walk, docked beside it,
        /// never takes the camera.
        public var companionOf: String? = nil
        /// The record the companion copies its facts from.
        public var exampleRecord: ExampleRecord? = nil
        /// The what-if this amendment adds, compiled with no author call.
        public var whatIf: String? = nil
        /// The section whose example the whiteboard walks this turn; written as one Prose pointing there.
        public var whiteboardSection: String? = nil
        /// The explanation way's decision on the turn that sent an agent, for its result island's author.
        /// Set by Decide, never by Jev.
        public var picture: Picture? = nil

        public struct Picture: Sendable, Equatable {
            /// A `NamedPicture` raw value; `nil` when none or the top answer was `none`.
            public var namedKind: String?
            /// Read against `namedCut` (`namedPictureCut`).
            public var namedP: Double
            public var namedCut: Double
            /// `nil` when no main way scored.
            public var main: Decide.ExplainWay?

            public init(namedKind: String?, namedP: Double, namedCut: Double, main: Decide.ExplainWay?) {
                self.namedKind = namedKind
                self.namedP = namedP
                self.namedCut = namedCut
                self.main = main
            }

            public var namedAsked: Bool { namedKind != nil && namedP >= namedCut }

            /// e.g. `named=timeline@0.73/0.70 main=none`.
            public var traceText: String {
                let named = namedKind.map { "\($0)@\(String(format: "%.2f", namedP))/\(String(format: "%.2f", namedCut))" }
                return "named=\(named ?? "none") main=\(main?.rawValue ?? "none")"
            }
        }

        /// At or above it, the agent run is asked for real images.
        public static let imagesCut = 0.5

        public var wantsImages: Bool { (needsImages ?? 0) >= Self.imagesCut }

        public init(purposes: [Share] = [], namedFormat: Choice<NamedFormat>? = nil,
                    explanationNeed: Double? = nil, exactValues: Double? = nil, needsImages: Double? = nil) {
            self.needsImages = needsImages
            self.purposes = purposes
            self.namedFormat = namedFormat
            self.explanationNeed = explanationNeed
            self.exactValues = exactValues
        }
    }

    /// `nil` when Jev answered none of them.
    public var presentation: Presentation? {
        guard purpose != nil || namedFormat != nil || explanationNeed != nil || exactValues != nil
                || needsImages != nil || changesProject != nil || skill != nil else { return nil }
        var shares = (probabilities[Key.purpose.rawValue] ?? [:]).compactMap { key, value in
            Purpose(rawValue: key).map { Presentation.Share(purpose: $0, share: value) }
        }
        if shares.isEmpty, let purpose { shares = [Presentation.Share(purpose: purpose.value, share: purpose.confidence)] }
        shares.sort { $0.share == $1.share ? $0.purpose.rawValue < $1.purpose.rawValue : $0.share > $1.share }
        var presentation = Presentation(purposes: shares, namedFormat: namedFormat,
                                        explanationNeed: explanationNeed?.score, exactValues: exactValues,
                                        needsImages: needsImages)
        presentation.skill = skill
        presentation.changesProject = changesProject
        return presentation
    }

    /// One line per question with probabilities, highest first: `jev probabilities moment=final target: I1=0.73 none=0.27`.
    public func probabilityLines(_ moment: String) -> [String] {
        Self.probabilityKeys.compactMap { key in
            guard let values = probabilities[key.rawValue], !values.isEmpty else { return nil }
            let listed = values.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                .map { "\($0.key)=\(($0.value * 100).rounded() / 100)" }.joined(separator: " ")
            return "jev probabilities moment=\(moment) \(key.rawValue): \(listed)"
        }
    }

    /// `unanswered` when absent.
    public var traceReason: String {
        func noul(_ value: Double?) -> String { value.map { "\($0)" } ?? "unanswered" }
        func choice<V: RawRepresentable<String>>(_ value: Choice<V>?) -> String {
            value.map { "\($0.value.rawValue)@\($0.confidence)" } ?? "unanswered"
        }
        func reference(_ value: Choice<String>?) -> String {
            value.map { "\($0.value)@\($0.confidence)" } ?? "none"
        }
        var parts = [
            "kind=\(choice(turnKind))",
            "needs_work=\(noul(needsWork))",
            "intelligible=\(noul(requestIntelligible))",
            "coverage=\(choice(contextCoverage))",
            "task_specified=\(noul(taskSpecified))",
            "accepts_pending_offer=\(noul(acceptsPendingOffer))",
        ]
        if let answerInContext { parts.append("answer_in_context=\(answerInContext)") }
        if let controlKind { parts.append("control_kind=\(choice(controlKind))") }
        if let wantsWebsite { parts.append("wants_website=\(wantsWebsite)") }
        if let urlKnown { parts.append("url_known=\(urlKnown)") }
        if let bestRoute { parts.append("best_route=\(choice(bestRoute))") }
        if let skill { parts.append("skill=\(reference(skill))") }
        if openTask != nil || taskAction != nil {
            parts.append("open_task=\(reference(openTask)) task_action=\(choice(taskAction))")
        }
        if let whichTask { parts.append("which_task=\(reference(whichTask))") }
        if let target { parts.append("target=\(reference(target))") }
        if let thingOnBoard { parts.append("thing_on_board=\(reference(thingOnBoard))") }
        if let answerSource { parts.append("answer_source=\(choice(answerSource))") }
        if let editMode { parts.append("edit_mode=\(choice(editMode))") }
        if let blockShape { parts.append("block_shape=\(choice(blockShape))") }
        if let needsBoardMemory { parts.append("needs_board_memory=\(needsBoardMemory)") }
        if let explicitBackgroundAction { parts.append("explicit_background_action=\(explicitBackgroundAction)") }
        if let namesPart { parts.append("names_part=\(namesPart)") }
        if let whichPart { parts.append("which_part=\(reference(whichPart))") }
        if let wantsWalk { parts.append("wants_walk=\(wantsWalk)") }
        if let explanationFeedback { parts.append("explanation_feedback=\(explanationFeedback)") }
        if let agentRunMove { parts.append("agent_run_move=\(choice(agentRunMove))") }
        if let answersQuestion { parts.append("answers_question=\(reference(answersQuestion))") }
        if let takesRecommendation { parts.append("takes_recommendation=\(takesRecommendation)") }
        if let saysWait { parts.append("says_wait=\(saysWait)") }
        if let alsoSends { parts.append("also_sends=\(alsoSends)") }
        if let enoughToStart { parts.append("enough_to_start=\(enoughToStart.score)") }
        if let agentCanStart { parts.append("agent_can_start=\(agentCanStart)") }
        if let brainstormMove { parts.append("brainstorm_move=\(choice(brainstormMove))") }
        if let brainstormPick { parts.append("brainstorm_pick=\(reference(brainstormPick))") }
        if let decideMove { parts.append("decide_move=\(choice(decideMove))") }
        if let decidePick { parts.append("decide_pick=\(reference(decidePick))") }
        if let personAct { parts.append("person_act=\(choice(personAct))") }
        if let walkSubject { parts.append("walk_subject=\(reference(walkSubject))") }
        if let subjectOnBoard { parts.append("subject_on_board=\(subjectOnBoard)") }
        if let oneReading { parts.append("one_reading=\(oneReading.score)@\(oneReading.confidence)") }
        if let requestFinished { parts.append("request_finished=\(requestFinished)") }
        if let detailedBrief { parts.append("detailed_brief=\(detailedBrief)") }
        let way: [(String, Double?)] = [
            ("acts_on_things", actsOnThings), ("state_changes", stateChanges), ("branches", branches),
            ("actors_exchange", actorsExchange), ("time_order", timeOrder), ("causal_chain", causalChain),
            ("compares", compares), ("implement", implement), ("newcomer", newcomer),
            ("you_can_change_it", youCanChangeIt), ("on_data_structure", onDataStructure),
            ("structure_only", structureOnly), ("hands_off", handsOff), ("named_states", namedStates),
            ("tables_and_relations", tablesAndRelations), ("data_path", dataPath), ("fixed_stages", fixedStages),
            ("plan_versus_built", planVersusBuilt), ("measured_numbers", measuredNumbers),
        ]
        for (key, value) in way { if let value { parts.append("\(key)=\(value)") } }
        return parts.joined(separator: " ")
    }
}

extension JevAnswers: CustomReflectable {}

// Replay (`CanvasMac replay-decide`) reads the trace's Jev answers back unchanged.
extension JevAnswers._Fields: Codable {}
extension JevAnswers: Codable {
    public init(from decoder: Decoder) throws { _box = _Box(try _Fields(from: decoder)) }
    public func encode(to encoder: Encoder) throws { try _box.fields.encode(to: encoder) }
}
extension JevAnswers.Choice: Codable where Value: Codable {}
