import Foundation

// What one turn (or event) does, decided once by `Decide.plan`; nothing after it changes placement or dispatch.
// Nested in `Decide` to avoid the module's top-level `Channel` and test support's `Event`.

extension Decide {

    // MARK: - Intent

    public typealias EditMode = JevAnswers.EditMode
    public typealias TaskAction = JevAnswers.TaskAction

    /// Which task a work turn is about and what it does to it.
    public struct TaskRef: Sendable, Equatable {
        /// `nil` opens a new task.
        public var task: UUID?
        public var action: TaskAction
        /// A held request completed or accepted by this turn. `nil` sends the turn's own words.
        public var brief: String?
        /// An earlier request this turn sends: its words go first in the brief, the turn's own after them.
        public var earlier: String? = nil
        /// `task_specified` below its cut: the brief opens for review and Canvas asks what to do.
        public var unclear: Bool
        /// Jev's `detailed_brief` and `task_specified`, read by `BriefReviewPolicy`.
        public var detailedBrief: Double?
        public var taskSpecified: Double?
        /// Only when the person asked: the Send to agent button, words naming the notepad, or a send while
        /// writing in it. Never on a refine.
        public var usesNotepad: Bool = false
        /// One instruction, two outputs; the result is written into the notepad.
        public var notepadOutput: Bool = false
        /// A brief asked for with "content comes next": it opens at once with its task empty.
        public var opensEmpty: Bool = false
        /// `which_action` show_brief. `nil` when no plan set it: `BriefReviewPolicy` reads the words.
        public var reviewAsked: Bool? = nil
        /// The voice says the refine's receipt itself, so Canvas says no task-event line (`HandOffLine.voiceSaidReceipt`).
        public var voiceSaysReceipt: Bool = false
        /// A reroute's destination, from the person's words. `nil`: no route word heard, so Canvas asks.
        public var route: BackgroundRoutePreference? = nil

        public init(task: UUID?, action: TaskAction, brief: String? = nil, unclear: Bool = false,
                    detailedBrief: Double? = nil, taskSpecified: Double? = nil) {
            self.task = task
            self.action = action
            self.brief = brief
            self.unclear = unclear
            self.detailedBrief = detailedBrief
            self.taskSpecified = taskSpecified
        }

        public static let new = TaskRef(task: nil, action: .new)
    }

    /// Which walk is named beside it, on `Intent.control`.
    public enum WalkControl: Sendable, Equatable, Codable {
        case next
        case back
        /// 0-based. "Start over" is `goto(0)`.
        case goto(Int)
        case resume
        /// "Hold on": ends nothing.
        case pause
        case stop
    }

    public enum ServeControl: Sendable, Equatable, Codable {
        case start
        case restart
        case stop
        /// Retry, or Check again for Node.js.
        case retry
        case downloadNode
        case applyComments
        /// 1-based.
        case page(Int)
        case next
        case previous
        /// One page, maximised, with nothing around it.
        case present
        case exitPresent

        public var rawValue: String {
            switch self {
            case .start: "start"
            case .restart: "restart"
            case .stop: "stop"
            case .retry: "retry"
            case .downloadNode: "download_node"
            case .applyComments: "apply_comments"
            case let .page(number): "page_\(number)"
            case .next: "next"
            case .previous: "previous"
            case .present: "present"
            case .exitPresent: "exit_present"
            }
        }

        public var buttonTitle: String? {
            switch self {
            case .start: "Start"
            case .restart: "Restart"
            case .stop: "Stop"
            case .retry: "Retry"
            case .downloadNode: "Download Node.js"
            case .applyComments: "Apply comments"
            default: nil
            }
        }
    }

    public enum ServeOutcome: Sendable, Equatable {
        case done
        case awaitingConsent
        case failed
    }

    public enum OfferReply: String, Sendable, Equatable {
        case accept
        case decline
    }

    public enum Intent: Sendable, Equatable {
        case answer
        case work(TaskRef)
        /// `nil` for the last shown walk, or a control that names no walk (stop, pause).
        case control(WalkControl, root: Address?)
        case offerReply(OfferReply)
        case noise
        case edit(Address, EditMode)
        /// Never amends.
        case show(Address)
        /// A minimized island is restored first.
        case present(Address)
        case restorePresentation
        case serve(ServeControl, Address)
        /// Of the document, or of the block when the address names a part.
        case undo(Address)
        case endFocus(SurfaceID)
        case createDocument(DocumentKind.ID)
        case focusDocument(SurfaceID)
        case sendDocument(SurfaceID)
        case showBrief(String)
        /// The address's part is the block it is in when words or a highlight name it; words are `TurnPlan.editWords`.
        case splitBrief(Address)
        case workflow(WorkflowTurn)
        /// The voice model names the site.
        case openBrowser
    }

    /// `typed`: the workflow's lines are written, not spoken.
    public enum WorkflowTurn: Sendable, Equatable {
        /// With the selected drawing when there is one; shown on the plan sheet.
        case compile(String, typed: Bool)
        case run(typed: Bool)
        case cancel
        case answer(String)
        /// Loads a saved workflow; `rest` ("on this") goes to the entry steps with the selection.
        case runSaved(name: String, rest: String, typed: Bool)
        case listSaved

        public var traceName: String {
            switch self {
            case .compile: "compile"
            case .run: "run"
            case .cancel: "cancel"
            case .answer: "answer"
            case .runSaved: "runSaved"
            case .listSaved: "listSaved"
            }
        }
    }

    // MARK: - Channels

    public typealias ChannelID = String

    /// `plan()` names the capabilities a piece needs and the registry picks the channel.
    public struct ChannelCapabilities: OptionSet, Sendable, Hashable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }

        public static let spatial = ChannelCapabilities(rawValue: 1 << 0)
        public static let stepwise = ChannelCapabilities(rawValue: 1 << 1)
        public static let exact = ChannelCapabilities(rawValue: 1 << 2)
        public static let editable = ChannelCapabilities(rawValue: 1 << 3)
        public static let interactive = ChannelCapabilities(rawValue: 1 << 4)
    }

    /// Adding a channel is one conformance registered in a `ChannelRegistry`; `plan()` is unchanged.
    public protocol Channel: Sendable {
        var id: ChannelID { get }
        var capabilities: ChannelCapabilities { get }
    }

    public struct StandardChannel: Channel, Equatable {
        public let id: ChannelID
        public let capabilities: ChannelCapabilities

        public init(id: ChannelID, capabilities: ChannelCapabilities) {
            self.id = id
            self.capabilities = capabilities
        }

        public static let voice = StandardChannel(id: "voice", capabilities: [])
        public static let island = StandardChannel(id: "island",
                                                   capabilities: [.exact, .editable, .interactive])
        public static let whiteboard = StandardChannel(id: "whiteboard", capabilities: [.spatial, .stepwise])
    }

    /// In registration order.
    public struct ChannelRegistry: Sendable {
        public private(set) var channels: [any Channel]

        public init(_ channels: [any Channel] = []) {
            self.channels = channels
        }

        public static let shipped = ChannelRegistry([StandardChannel.voice, StandardChannel.island,
                                                     StandardChannel.whiteboard])

        /// A channel with an id already registered replaces it.
        public mutating func register(_ channel: any Channel) {
            channels.removeAll { $0.id == channel.id }
            channels.append(channel)
        }

        /// Has every capability in `needs` and the fewest others; earlier registered wins a tie.
        public func best(for needs: ChannelCapabilities) -> (any Channel)? {
            var best: (channel: any Channel, extra: Int)?
            for channel in channels where channel.capabilities.isSuperset(of: needs) {
                let extra = channel.capabilities.subtracting(needs).rawValue.nonzeroBitCount
                if best == nil || extra < best!.extra { best = (channel, extra) }
            }
            return best?.channel
        }

        public func channel(id: ChannelID) -> (any Channel)? {
            channels.first { $0.id == id }
        }
    }

    // MARK: - Pieces

    /// Held once, on `TurnPlan.voiceBudget`.
    public enum VoiceBudget: Sendable, Equatable {
        case full
        /// Two sentences and one nudge question pointing at the other pieces.
        case gistAndNudge
        case oneAcknowledgingLine
        /// One or two sentences about what the view moved to, with no other piece to point at.
        case short
        /// One reply over an island's blocks: one or two sentences per block, each opened by its cue marker.
        case walk
        /// "Did you mean …?"
        case guessMeaning
        /// `one_reading` level 0.
        case askToRepeat
        /// Names the readings that fit (`one_reading` level 1).
        case askWhichMeant
        /// Only what the context states, then that Canvas is checking (a lookup was sent).
        case answerAndCheck
        case none

        /// Bicycle asks what the person meant instead of answering.
        public var clarifies: Bool { [.guessMeaning, .askToRepeat, .askWhichMeant].contains(self) }
    }

    public enum PieceContent: Sendable, Equatable {
        case voice
        /// Said without calling the voice model.
        case line(String)
        case island(request: String)
        case whiteboard(request: String)
        case steps([String])
        /// Yes or no unless told otherwise.
        case decision(question: String, options: [String] = ["Yes", "No"])
    }

    /// A new process question gets a new drawing area beside the others; only a
    /// turn that points at a drawing changes it.
    public enum DrawingMode: Sendable, Equatable {
        case new
        case edit(Address)
        /// Walk the drawing box by box in arrow order, drawing nothing new.
        case walk(Address)
    }

    // MARK: - Explanation way

    public enum ExplainWay: String, Sendable, CaseIterable, Codable {
        case stateWalk = "state_walk"
        case flowchart
        case sequence
        case pipeline
        case causeChain = "cause_chain"
        case timeline
        /// Parts and connections, in tiers.
        case structure
        case swimlane
        case stateMachine = "state_machine"
        /// An entity diagram.
        case schema
        /// One kind of data hop by hop, and where it crosses a trust boundary.
        case dataFlow = "data_flow"
        /// What was planned beside what was built, part by part.
        case saidVsBuilt = "said_vs_built"
        case chart
        case comparison
        case code
        /// A support for a newcomer to an idea that needs a guided explanation.
        case analogy

        /// In tie order.
        public static let mains: [ExplainWay] = [.stateWalk, .flowchart, .sequence, .pipeline, .causeChain, .timeline,
                                                  .structure, .swimlane, .stateMachine, .schema, .dataFlow,
                                                  .saidVsBuilt, .chart]
        public static let scored: [ExplainWay] = mains + [.comparison, .code]

        /// Played step by step over a worked example, so the example writer writes one. `false` for a figure
        /// read as a whole (timeline, entity diagram, said-vs-built, chart).
        public var walked: Bool {
            switch self {
            case .timeline, .schema, .saidVsBuilt, .chart: false
            default: true
            }
        }

        /// A walked way anywhere, or any main way on the whiteboard (its steps are drawn from the example).
        public func needsExample(onIsland: Bool) -> Bool {
            Self.mains.contains(self) && (walked || !onIsland)
        }

        /// The island draws these; none is a structure to mark up. `nil`: the selection decides by `you_can_change_it`.
        public var home: Explanation.Place? {
            switch self {
            case .flowchart, .timeline, .schema, .dataFlow, .saidVsBuilt, .chart: return .island
            default: return nil
            }
        }

        /// Empty on a support way.
        public var instruction: String {
            switch self {
            case .stateWalk:
                "State walk: draw the example's items and the places that hold state (such as a queue and a "
                    + "visited set). Each step moves or restyles the items that change."
            case .flowchart:
                "Flowchart: a start, the steps as boxes and each decision as a diamond whose exits are labelled "
                    + "with its answers (yes, no). Draw each step and each check once, with an edge back for each "
                    + "repeat, then walk the case through them."
            case .sequence:
                "Sequence: the actors are columns. Each step is one message from one actor to another."
            case .causeChain:
                "Cause chain: the quantities are nodes and the arrows are causes. Each step follows one cause. "
                    + "Mark the loops."
            case .pipeline:
                "Pipeline: the stages in order. Each step shows what goes into and comes out of one stage."
            case .timeline:
                "Timeline: one lane per actor (for a log or trace with several actors, never one lane for "
                    + "everything; one lane is right when the durations are the point), on one shared clock with its "
                    + "unit: a span for what took time (no end if it is still running) and a mark for each single "
                    + "event, its kind saying what it is (a deploy, a config change, an alert, a call, a wait, an "
                    + "error), not who did it. Times from a log are clock strings as the log gives them, with the "
                    + "time zone as the unit. Place only times the material states."
            case .structure:
                "Structure: the parts as boxes grouped into named tiers, arrows for how they connect. Walk one "
                    + "request or call across the tiers."
            case .swimlane:
                "Swimlane: one lane per role. Each step sits in the lane of the role that does it; a hand-off is an "
                    + "arrow to the next lane, labelled with what is handed over."
            case .stateMachine:
                "State machine: the named states are nodes, each event is a labelled arrow from the old state to the "
                    + "new one. Mark the start state. Walk one real path, moving the current mark one event at a time."
            case .schema:
                "Schema: one box per table or record type with its key fields, and a line for each reference from "
                    + "one table to another, labelled with its cardinality (one to many, many to many). Nothing moves."
            case .dataFlow:
                "Data flow: the parts that read, change or store the data are boxes, and each arrow says what it "
                    + "carries at that hop. Draw a dashed trust boundary where input from outside the system enters a "
                    + "part that trusts it. Walk one piece of data from where it enters to where it ends up."
            case .saidVsBuilt:
                "Said and built: the same figure twice, what was planned or said and what was built, with each part "
                    + "marked added, removed, changed or the same."
            case .chart:
                "Chart: plot only the numbers the material states, with what varied on one axis and what was "
                    + "measured on the other. Never make up a value. Say where the numbers come from, and the time "
                    + "they cover when the material states it. A percentile or a mean needs about 20 samples; with fewer, show the largest "
                    + "value or each value, with n."
            case .comparison, .code, .analogy:
                ""
            }
        }
    }

    /// The main way, support ways, where the walk goes, and the Jev answers the makers read.
    public struct Explanation: Sendable, Equatable {
        public enum Place: String, Sendable, Equatable {
            case whiteboard
            case island
        }

        public var main: ExplainWay
        /// Comparison and code when their U reached the cost line; the analogy for a newcomer.
        public var supports: [ExplainWay]
        public var place: Place
        public var newcomer: Double
        public var implement: Double
        public var compares: Double
        public var exactValues: Double
        /// `on_data_structure` at its cut, or a pack put the example on the whiteboard: the example writer
        /// makes one up and may not decline the walk.
        public var forced: Bool
        /// The best main way below `main` needing no island example, with its U and cut
        /// (`Thresholds.explainWayFallbackCut`); used when the example writer finds no process for `main`.
        public var fallback: Fallback? = nil

        public struct Fallback: Sendable, Equatable {
            public var way: ExplainWay
            public var u: Double
            public var cut: Double
            public init(way: ExplainWay, u: Double, cut: Double) {
                self.way = way
                self.u = u
                self.cut = cut
            }
            public var reachesCut: Bool { u >= cut }
        }

        public init(main: ExplainWay, supports: [ExplainWay] = [], place: Place, newcomer: Double = 0,
                    implement: Double = 0, compares: Double = 0, exactValues: Double = 0, forced: Bool = false) {
            self.forced = forced
            self.main = main
            self.supports = supports
            self.place = place
            self.newcomer = newcomer
            self.implement = implement
            self.compares = compares
            self.exactValues = exactValues
        }

        /// An answer at or above this turns on its value-driven line.
        public static let valueCut = 0.5

        public var exampleSize: String {
            main == .stateWalk ? (newcomer >= Self.valueCut ? "5 to 6 items" : "5 to 9 items")
                : (newcomer >= Self.valueCut ? "a small example" : "an example of a useful size")
        }

        public var valueLines: [String] {
            var lines: [String] = []
            if newcomer >= Self.valueCut {
                lines.append("The person is new to this idea: say one intuition sentence before step 1, and use the "
                             + "smallest example that still meets this rule: the main behaviour happens at least two "
                             + "times and one case turns out differently.")
            }
            if implement >= Self.valueCut {
                lines.append("The person wants to code it: each step carries `line`, the number of the pseudocode "
                             + "line it runs (line 1 is the first line).")
            }
            if compares >= Self.valueCut {
                lines.append("The person compares variants: keep the same example for every variant.")
            }
            if exactValues >= Self.valueCut {
                lines.append("The person needs exact values: put the numbers on the items.")
            }
            return lines
        }

        public var instructions: String {
            ([main.instruction] + valueLines).filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    public struct Piece: Sendable, Equatable {
        public var id: String
        public var channel: ChannelID
        public var content: PieceContent
        public var target: Address?
        /// Reserved now so a cue can point at it before it exists.
        public var reserved: Address?
        /// `nil` for a reply.
        public var urgency: Urgency?
        /// Whiteboard pieces only.
        public var drawing: DrawingMode?
        /// Explained-process pieces only.
        public var way: ExplainWay?
        /// Holds a pack's sections while the whiteboard holds its picture. Not a
        /// picture piece (one picture owner per turn); its walk section points at the whiteboard.
        public var holdsSections = false

        /// Kind plus address, so a revision can tell two islands apart.
        public static func id(_ kind: String, _ address: Address) -> String {
            kind + ":" + address.optionKey
        }

        public init(id: String, channel: ChannelID, content: PieceContent,
                    target: Address? = nil, reserved: Address? = nil, urgency: Urgency? = nil,
                    drawing: DrawingMode? = nil, way: ExplainWay? = nil) {
            self.way = way
            self.id = id
            self.channel = channel
            self.content = content
            self.target = target
            self.reserved = reserved
            self.urgency = urgency
            self.drawing = drawing
        }
    }

    // MARK: - Offers

    public enum OfferKind: Sendable, Equatable, Codable {
        /// "Want me to send an agent?" after a source answer that applies a plan.
        case sendAgent(brief: String)
        /// `task_specified` said no. A bare yes answers nothing; the next turn carries the work.
        case askTask(brief: String)
        /// After a question paused a walk; yes resumes, no ends it. `step` is
        /// 1-based. `root` is a whiteboard walk's root, or a Loop walk's island and statement.
        case continueWalk(root: Address, step: Int?)
        /// Push, send, publish. A yes confirms to that task.
        case consent(task: UUID)
        /// "Which model did you mean?" The next turn's route words steer the running work or send this
        /// request; a yes alone answers nothing.
        case route(ambiguity: String, brief: String)
        /// A yes moves the view; nothing is written.
        case look(Address)
        /// Every block was heard; a yes walks again from the first block.
        case restartWalk(root: Address)
        /// A yes re-submits `guess` as the transcript, before Decide.
        case meaning(heard: String, guess: String)
        /// A voice edit whose part Jev could not tell; `words` and `mode` are the held edit.
        case choosePart(surface: SurfaceID, options: [JevAnswers.Option], words: String, mode: EditMode)
        /// The combined visual score in its ask band.
        case drawOnWhiteboard(request: String, together: Bool)
        /// The combined project score in its ask band; a yes sends the lookup agent.
        case lookUpInProject(question: String)
        /// The combined walk score in its ask band; no explains `request` fresh.
        case walkOrFresh(root: Address, request: String)
        /// The combined task score in its ask band; yes refines `task`, no starts new.
        case addToTaskOrNew(task: UUID, request: String)
        /// Offered after a process answer on a new island. `root` is the reserved
        /// address; the minted island may have another id.
        case walkFlowchart(root: Address)
        /// A PR too big to map unasked; a yes builds its change map.
        case changeMap(PullRequestRef)
        /// A stop Jev was unsure of or that named no task. With `task` nil the reply names the task.
        case stopTask(task: UUID?)
        /// Browser confidence in its ask band; a yes opens `request` at the URL the voice model writes.
        case openInBrowser(request: String)
        /// Operate-page confidence in its ask band; a yes sends `brief` to a browser agent, in `tab` when named.
        case operateOnWebsite(brief: String, tab: String?)
        /// The guide tour's own held question; Jev's answer resolves it.
        case guide(GuideQuestion)
        /// A PR pasted with no words; a yes writes its first explanation island.
        case diveIntoPullRequest(PullRequestRef)
        /// A skill island walk ended on its ways deeper; Jev's `offer_choice` picks one.
        case waysDeeper(island: SurfaceID, options: [JevAnswers.Option], pr: PullRequestRef?)
        /// `agent_can_start` in its ask band. A bare yes asks again.
        case brainstormOrOneShot(request: String)
        /// A brainstorm fork that needs evidence; the pick returns to the brainstorm.
        case decideFork(fork: String)
        /// The top action was under its floor, or two picture places tied. `first`/`second` are `ActionCatalogue` keys.
        case chooseAction(first: String, second: String, request: String)
        /// Two islands could be meant (`walk_subject` within `islandTieMargin`, or a skill mismatch), or two
        /// collide for an answer (`forAnswer`) in the place layer. The chosen one is walked or gets the answer.
        case chooseIsland(first: SurfaceID, second: SurfaceID, request: String, forAnswer: Bool = false)
        /// `on_data_structure` between `askDrawLow` and `askDrawHigh` on a concept follow-up. A no records a
        /// decline (`BoardState.drawDeclinedSubject`).
        case drawOnBoard(subject: String)
        /// The last open question of a send-ending loop closed; a yes sends as the card's Send the brief does.
        case sendLoopBrief(pack: String, request: String)
        /// Other work asked for while a loop is live; yes drops the loop and opens `request`, no forgets it.
        case dropLoopForWork(pack: String, request: String)
        /// A background agent's question; a reply goes back to that agent.
        case agentQuestion(AgentQuestionOffer)
    }

    /// One item of an agent's open question, as the turn router reads it.
    public struct AgentQuestionOffer: Sendable, Equatable, Codable {
        public let questionID: String
        /// The item's question text; the answer is keyed by it.
        public let item: String
        public let options: [JevAnswers.Option]

        public init(questionID: String, item: String, options: [JevAnswers.Option]) {
            self.questionID = questionID
            self.item = item
            self.options = options
        }
    }

    /// Held as the dispatch sheet holds its Send. The lines are the tour's fixed replies.
    public struct GuideQuestion: Sendable, Equatable, Codable {
        public enum Kind: String, Sendable, Equatable, Codable {
            case agentOffer = "agent_offer"
            case pickBoard = "pick_board"
        }

        public var kind: Kind
        public var asked: String
        /// Empty for a yes or no.
        public var options: [JevAnswers.Option]
        public var acceptLine: String
        public var declineLine: String

        public init(kind: Kind, asked: String, options: [JevAnswers.Option] = [], acceptLine: String,
                    declineLine: String) {
            self.kind = kind
            self.asked = asked
            self.options = options
            self.acceptLine = acceptLine
            self.declineLine = declineLine
        }
    }

    public enum GuideAnswer: Sendable, Equatable {
        case accept(GuideQuestion.Kind)
        case decline(GuideQuestion.Kind)
        case pick(String)
    }

    public struct Offer: Sendable, Equatable, Codable {
        public var asked: String
        public var kind: OfferKind
        /// The walk's steps predate the edit, so a yes rewrites them from the drawing as it is now.
        public var afterEdit: Bool
        /// The options Decide named for a choice; they label its buttons.
        public var choices: [JevAnswers.Option]?

        public init(asked: String, kind: OfferKind, afterEdit: Bool = false, choices: [JevAnswers.Option]? = nil) {
            self.asked = asked
            self.kind = kind
            self.afterEdit = afterEdit
            self.choices = choices
        }

        public init(asked: String, brief: String) {
            self.init(asked: asked, kind: .sendAgent(brief: brief))
        }

        /// `nil` when a yes alone answers nothing.
        public var onAccept: Intent? {
            switch kind {
            case .sendAgent: .work(.new)
            case .askTask, .route: nil
            case let .continueWalk(root, _): .control(.resume, root: root)
            case let .consent(task): .work(TaskRef(task: task, action: .confirm))
            case let .look(address): .show(address)
            case .meaning: .answer
            case let .restartWalk(root): .control(.goto(0), root: root)
            // Planned by `accept` itself.
            case .choosePart, .drawOnWhiteboard, .lookUpInProject, .walkOrFresh, .addToTaskOrNew,
                 .walkFlowchart, .changeMap, .stopTask, .openInBrowser, .operateOnWebsite, .guide,
                 .diveIntoPullRequest, .waysDeeper, .brainstormOrOneShot, .decideFork, .drawOnBoard, .chooseAction,
                 .chooseIsland, .sendLoopBrief, .dropLoopForWork, .agentQuestion: nil
            }
        }

        /// Answered by a bare yes or no, like the combined-score questions.
        public var isVoiceQuestion: Bool {
            switch kind {
            case .look, .restartWalk, .meaning, .choosePart, .drawOnWhiteboard, .lookUpInProject,
                 .walkOrFresh, .addToTaskOrNew, .walkFlowchart, .changeMap, .stopTask, .openInBrowser,
                 .operateOnWebsite, .diveIntoPullRequest, .waysDeeper, .brainstormOrOneShot, .decideFork, .drawOnBoard, .continueWalk,
                 .chooseAction, .chooseIsland, .sendLoopBrief, .dropLoopForWork: true
            default: false
            }
        }

        public var brief: String? {
            switch kind {
            case let .sendAgent(brief), let .askTask(brief), let .route(_, brief): brief
            case let .lookUpInProject(question): question
            case let .addToTaskOrNew(_, request), let .openInBrowser(request): request
            case let .operateOnWebsite(brief, _): brief
            case let .brainstormOrOneShot(request): request
            case let .decideFork(fork): fork
            case let .chooseAction(_, _, request), let .chooseIsland(_, _, request, _): request
            case let .sendLoopBrief(_, request), let .dropLoopForWork(_, request): request
            case .stopTask: nil
            case .continueWalk, .consent, .look, .restartWalk, .meaning, .choosePart, .drawOnWhiteboard,
                 .walkOrFresh, .walkFlowchart, .changeMap, .guide, .diveIntoPullRequest, .waysDeeper,
                 .drawOnBoard, .agentQuestion: nil
            }
        }
    }

    public enum DrawDecline: Sendable, Equatable {
        /// Not asked again until the subject changes.
        case record(String)
        /// `continues_subject` new.
        case expire
    }

    // MARK: - The plan

    public enum Placement: Sendable, Equatable {
        case newIsland
        case amend(Address)
        case none
    }

    public enum PlanSource: String, Sendable, Equatable, Codable {
        /// Jev's answers on the pause.
        case pause
        case final
        /// No Jev answers: a button, the guide tour, a click, a workflow.
        case app
        /// After the voice model recalled board evidence; a recall never authorizes work by itself.
        case recall
        case event
    }

    /// So the voice says it did only what ran.
    public enum Action: Sendable, Equatable {
        case show(Address)
        case present(Address)
        case restorePresentation
        case serve(ServeControl, Address)
        case move(Address)
        /// At the reserved address.
        case draw(Address)
        /// At the reserved address.
        case openIsland(Address)
        case amend(Address)
        case dispatch(TaskRef)
        case send(TaskRef)
        /// Moves the ref's task (the most recent when nil) to the ref's route.
        case reroute(TaskRef)
        case stopSpeaking
        /// A brief request's outcome.
        case say(String)
        case changeMap(ChangeMapAction)
        /// Read like an address bar entry; empty opens Google's home page.
        case openBrowserTab(String)
        case guide(GuideAnswer)
        /// The person's answer to one item of a background agent's question.
        case answerAgent(questionID: String, item: String, answer: String)
    }

    /// Built in the background, not by an agent; lands as one island whose id starts with `islandPrefix`.
    public enum ChangeMapAction: Sendable, Equatable {
        /// `walk`: the walk starts when the map is on the board.
        case build(PullRequestRef, walk: Bool)
        /// The gist, then the cards in order.
        case walk(SurfaceID)
        /// Opens px0 at a card's file and line (`Address(surface: island, part: card id)`).
        case openFile(Address)

        public static let islandPrefix = "changemap-"

        public static func isChangeMap(_ surface: SurfaceID) -> Bool {
            surface.hasPrefix(islandPrefix)
        }
    }

    /// On `.uncovered` the voice states no names, paths, numbers or quotes it does not have.
    public enum Grounding: String, Sendable, Equatable {
        case covered
        case uncovered
    }

    /// Where a turn's instruction goes among the person's tasks.
    public enum BoardTaskRoute: Sendable, Equatable {
        case join(id: UUID, label: String)
        /// Its id is the turn's, so the pause and final plans of one turn open the same task.
        case new(id: UUID, label: String)
        case none

        public var taskID: UUID? {
            switch self {
            case let .join(id, _), let .new(id, _): id
            case .none: nil
            }
        }

        public var label: String? {
            switch self {
            case let .join(_, label), let .new(_, label): label
            case .none: nil
            }
        }

        public var traceName: String {
            switch self {
            case .join: "join"
            case .new: "new"
            case .none: "none"
            }
        }
    }

    public struct TurnPlan: Sendable, Equatable {
        // One copy-on-write box, so the value is one pointer wide: at full size, debug builds overflowed a thread's stack.
        struct _Fields: Sendable, Equatable {
            var intent: Intent
            var pieces: [Piece]
            var placement: Placement
            var voiceBudget: VoiceBudget
            var offer: Offer?
            var actions: [Action]
            var walk: Walk?
            var grounding: Grounding
            var specificUncovered: Bool = false
            var source: PlanSource
            var version: Int
            var actor: Patch.Actor
            var browserTarget: String? = nil
            var answersOffer: OfferReply? = nil
            var answeredOffer: Offer? = nil
            var holdsView: Bool = false
            var pick: ShowPick? = nil
            var reading: Reading? = nil
            var placementPick: ShowPick? = nil
            var report: ReportAnswer? = nil
            var eventContext: String? = nil
            var eventFallbackLine: String? = nil
            var editWords: String? = nil
            var blockShape: JevAnswers.BlockShape? = nil
            var presentation: JevAnswers.Presentation? = nil
            var explanation: Explanation? = nil
            var explainDecision: String? = nil
            var briefDecision: String? = nil
            var lookDecision: String? = nil
            var planNotes: [String] = []
            var authorSkill: String? = nil
            var authorDepth: String? = nil
            var authorSections: [String]? = nil
            var authorCompanionOf: String? = nil
            var authorWhatIf: String? = nil
            var authorExampleRecord: ExampleRecord? = nil
            var redrawOf: Address? = nil
            var voiceTask: String? = nil
            var drawDecline: DrawDecline? = nil
            var packWalk: BoardState.PackWalk? = nil
            var videoOfIsland: SurfaceID? = nil
            var mockupRender: MockupRender? = nil
            var agentRun: AgentRunStep? = nil
            var brainstorm: BrainstormStep? = nil
            var agentRunFirst: AgentRunStep? = nil
            var brainstormFirst: BrainstormStep? = nil
            var decision: DecisionStep? = nil
            var skillSection: SkillSection? = nil
            var answersFeedback: Bool = false
            var queuesForDeepRun: String? = nil
            var queuedForRun: QueuedForRun? = nil
            var placeLine: String? = nil
            var stopsWalk: Bool = false
            var coverageDecision: String? = nil
            var combinedDecisions: [String] = []
            var authorFormat: JevAnswers.NamedFormat? = nil
            var holdsForFinal: Bool = false
            var waitsForRest: Bool = false
            var afterHoldingLine: Bool = false
            var drawingSpeech: DrawingSpeech? = nil
            var showsInPlace: Bool = false
            var boardTask: BoardTaskRoute? = nil
            var taskRouteLine: String? = nil
            var modelDispatchReviewAsked: Bool? = nil
            var taskInstruction: String? = nil
            var showTaskArea: BoardTaskRoute? = nil
            var namesListItems: Bool = false
            var answeredOn: Address? = nil
            var guideHeldWork: String? = nil
            var guideReleasedWork: String? = nil
            var guideSpeaks: Bool = false
            var loopSpeaks: Bool = false
            var act: JevAnswers.PersonAct? = nil
            var held: TurnRecord.Outcome? = nil
            var twoWayDecision: String? = nil
            var twoWaySubject: String? = nil
            var walkLookup: String? = nil
            var answersOnFrame: BoardState.PausedWalk? = nil
            var sourceAnswer: SourceAnswer? = nil
            var showsSourceUnit: SourceUnitShow? = nil
            var pictureIfExchange: TurnPlan? = nil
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

        public var intent: Intent {
            get { _box.fields.intent }
            set { _cow(); _box.fields.intent = newValue }
            _modify { _cow(); yield &_box.fields.intent }
        }
        public var pieces: [Piece] {
            get { _box.fields.pieces }
            set { _cow(); _box.fields.pieces = newValue }
            _modify { _cow(); yield &_box.fields.pieces }
        }
        public var placement: Placement {
            get { _box.fields.placement }
            set { _cow(); _box.fields.placement = newValue }
            _modify { _cow(); yield &_box.fields.placement }
        }
        public var voiceBudget: VoiceBudget {
            get { _box.fields.voiceBudget }
            set { _cow(); _box.fields.voiceBudget = newValue }
            _modify { _cow(); yield &_box.fields.voiceBudget }
        }
        public var offer: Offer? {
            get { _box.fields.offer }
            set { _cow(); _box.fields.offer = newValue }
            _modify { _cow(); yield &_box.fields.offer }
        }
        public var actions: [Action] {
            get { _box.fields.actions }
            set { _cow(); _box.fields.actions = newValue }
            _modify { _cow(); yield &_box.fields.actions }
        }
        /// A walk to push for the speaker, e.g. over a process answer's steps.
        public var walk: Walk? {
            get { _box.fields.walk }
            set { _cow(); _box.fields.walk = newValue }
            _modify { _cow(); yield &_box.fields.walk }
        }
        public var grounding: Grounding {
            get { _box.fields.grounding }
            set { _cow(); _box.fields.grounding = newValue }
            _modify { _cow(); yield &_box.fields.grounding }
        }
        /// The question names a specific source (board, paste, project, file, PR) the context does not hold:
        /// the voice reads it first or says it does not have it. `false` on general knowledge and covered plans.
        public var specificUncovered: Bool {
            get { _box.fields.specificUncovered }
            set { _cow(); _box.fields.specificUncovered = newValue }
            _modify { _cow(); yield &_box.fields.specificUncovered }
        }
        public var source: PlanSource {
            get { _box.fields.source }
            set { _cow(); _box.fields.source = newValue }
            _modify { _cow(); yield &_box.fields.source }
        }
        /// 1 for a turn's first plan; each revision adds one.
        public var version: Int {
            get { _box.fields.version }
            set { _cow(); _box.fields.version = newValue }
            _modify { _cow(); yield &_box.fields.version }
        }
        /// The turn's speaker, so the voice goes to them.
        public var actor: Patch.Actor {
            get { _box.fields.actor }
            set { _cow(); _box.fields.actor = newValue }
            _modify { _cow(); yield &_box.fields.actor }
        }
        /// Jev's `target` tab (at 0.5 or more); the page loads there when `open_browser_tab` names none.
        public var browserTarget: String? {
            get { _box.fields.browserTarget }
            set { _cow(); _box.fields.browserTarget = newValue }
            _modify { _cow(); yield &_box.fields.browserTarget }
        }
        /// The plan answers the held offer, whatever its intent. Decide clears the offer once this plan is
        /// handed off, so a later "yes" cannot run it again.
        public var answersOffer: OfferReply? {
            get { _box.fields.answersOffer }
            set { _cow(); _box.fields.answersOffer = newValue }
            _modify { _cow(); yield &_box.fields.answersOffer }
        }
        /// The held offer (the waiting turn record's) that `answersOffer` answers. Set once, by Decide.
        public var answeredOffer: Offer? {
            get { _box.fields.answeredOffer }
            set { _cow(); _box.fields.answeredOffer = newValue }
            _modify { _cow(); yield &_box.fields.answeredOffer }
        }
        /// Set by Decide: the person works on a card or types, and the result lands elsewhere. The view stays.
        public var holdsView: Bool {
            get { _box.fields.holdsView }
            set { _cow(); _box.fields.holdsView = newValue }
            _modify { _cow(); yield &_box.fields.holdsView }
        }
        /// Set by the place walk; `showPick` reads a default when unset.
        public var pick: ShowPick? {
            get { _box.fields.pick }
            set { _cow(); _box.fields.pick = newValue }
            _modify { _cow(); yield &_box.fields.pick }
        }
        /// `one_reading`; `nil` when Jev did not answer it.
        public var reading: Reading? {
            get { _box.fields.reading }
            set { _cow(); _box.fields.reading = newValue }
            _modify { _cow(); yield &_box.fields.reading }
        }
        /// Strong when the person named or selected the place, weak when guessed. `nil` reads as weak.
        public var placementPick: ShowPick? {
            get { _box.fields.placementPick }
            set { _cow(); _box.fields.placementPick = newValue }
            _modify { _cow(); yield &_box.fields.placementPick }
        }
        /// The agent report and half (changes or findings) this plan answers from.
        public var report: ReportAnswer? {
            get { _box.fields.report }
            set { _cow(); _box.fields.report = newValue }
            _modify { _cow(); yield &_box.fields.report }
        }
        /// What an event's voice piece is about, for the voice model. `nil` on a turn.
        public var eventContext: String? {
            get { _box.fields.eventContext }
            set { _cow(); _box.fields.eventContext = newValue }
            _modify { _cow(); yield &_box.fields.eventContext }
        }
        /// Said instead of the voice piece when no voice conversation is live. `nil` on a turn.
        public var eventFallbackLine: String? {
            get { _box.fields.eventFallbackLine }
            set { _cow(); _box.fields.eventFallbackLine = newValue }
            _modify { _cow(); yield &_box.fields.eventFallbackLine }
        }
        /// The turn's words, or the held words after a part choice. An instruct edit on a highlight carries the
        /// selected text, U+001F, then the words.
        public var editWords: String? {
            get { _box.fields.editWords }
            set { _cow(); _box.fields.editWords = newValue }
            _modify { _cow(); yield &_box.fields.editWords }
        }
        /// The person's words, else Jev's `block_shape`. `nil` keeps the block's shape.
        public var blockShape: JevAnswers.BlockShape? {
            get { _box.fields.blockShape }
            set { _cow(); _box.fields.blockShape = newValue }
            _modify { _cow(); yield &_box.fields.blockShape }
        }
        /// Jev's presentation answers, told to the island's author.
        public var presentation: JevAnswers.Presentation? {
            get { _box.fields.presentation }
            set { _cow(); _box.fields.presentation = newValue }
            _modify { _cow(); yield &_box.fields.presentation }
        }
        /// `nil` off a process answer, and on one whose way answers were all 0.
        public var explanation: Explanation? {
            get { _box.fields.explanation }
            set { _cow(); _box.fields.explanation = newValue }
            _modify { _cow(); yield &_box.fields.explanation }
        }
        public var explainDecision: String? {
            get { _box.fields.explainDecision }
            set { _cow(); _box.fields.explainDecision = newValue }
            _modify { _cow(); yield &_box.fields.explainDecision }
        }
        /// Words attached to a brief or a task before dispatch (`BriefReviewPolicy`).
        public var briefDecision: String? {
            get { _box.fields.briefDecision }
            set { _cow(); _box.fields.briefDecision = newValue }
            _modify { _cow(); yield &_box.fields.briefDecision }
        }
        /// A look request this plan turned into a view move.
        public var lookDecision: String? {
            get { _box.fields.lookDecision }
            set { _cow(); _box.fields.lookDecision = newValue }
            _modify { _cow(); yield &_box.fields.lookDecision }
        }
        /// Other `[canvas island-plan]` lines, each logged with ` op=…` added.
        public var planNotes: [String] {
            get { _box.fields.planNotes }
            set { _cow(); _box.fields.planNotes = newValue }
            _modify { _cow(); yield &_box.fields.planNotes }
        }
        /// Told to the author as Jev's skill pick. `nil` leaves Jev's pick.
        public var authorSkill: String? {
            get { _box.fields.authorSkill }
            set { _cow(); _box.fields.authorSkill = newValue }
            _modify { _cow(); yield &_box.fields.authorSkill }
        }
        /// `quick` or `full`, for a pack that teaches an idea.
        public var authorDepth: String? {
            get { _box.fields.authorDepth }
            set { _cow(); _box.fields.authorDepth = newValue }
            _modify { _cow(); yield &_box.fields.authorDepth }
        }
        /// A companion island holds the layers of a pack whose picture is on the whiteboard. `nil` writes the first pass.
        public var authorSections: [String]? {
            get { _box.fields.authorSections }
            set { _cow(); _box.fields.authorSections = newValue }
            _modify { _cow(); yield &_box.fields.authorSections }
        }
        /// `Presentation.companionOf` (with `Presentation.exampleRecord`).
        public var authorCompanionOf: String? {
            get { _box.fields.authorCompanionOf }
            set { _cow(); _box.fields.authorCompanionOf = newValue }
            _modify { _cow(); yield &_box.fields.authorCompanionOf }
        }
        /// Added as section `what-if-<id>`, compiled with no author call.
        public var authorWhatIf: String? {
            get { _box.fields.authorWhatIf }
            set { _cow(); _box.fields.authorWhatIf = newValue }
            _modify { _cow(); yield &_box.fields.authorWhatIf }
        }
        public var authorExampleRecord: ExampleRecord? {
            get { _box.fields.authorExampleRecord }
            set { _cow(); _box.fields.authorExampleRecord = newValue }
            _modify { _cow(); yield &_box.fields.authorExampleRecord }
        }
        /// The picture redrawn on the other surface (`redrawOnPlace`). The new walk plays the same example
        /// (`ExchangeRecordStore.walkedRecord`) and the voice skips the walk already seen.
        public var redrawOf: Address? {
            get { _box.fields.redrawOf }
            set { _cow(); _box.fields.redrawOf = newValue }
            _modify { _cow(); yield &_box.fields.redrawOf }
        }
        /// What the person does this turn, read once by Decide (`JevAnswers.act(cut:)`).
        public var act: JevAnswers.PersonAct? {
            get { _box.fields.act }
            set { _cow(); _box.fields.act = newValue }
            _modify { _cow(); yield &_box.fields.act }
        }
        /// A step Decide held because the person did not ask for it; it is the turn's outcome for that step.
        public var held: TurnRecord.Outcome? {
            get { _box.fields.held }
            set { _cow(); _box.fields.held = newValue }
            _modify { _cow(); yield &_box.fields.held }
        }
        /// One task the voice does in its own words this turn.
        public var voiceTask: String? {
            get { _box.fields.voiceTask }
            set { _cow(); _box.fields.voiceTask = newValue }
            _modify { _cow(); yield &_box.fields.voiceTask }
        }
        /// The Decide processor keeps the decline between turns. `nil` changes nothing.
        public var drawDecline: DrawDecline? {
            get { _box.fields.drawDecline }
            set { _cow(); _box.fields.drawDecline = newValue }
            _modify { _cow(); yield &_box.fields.drawDecline }
        }
        /// A pack's first-pass picture walked on the whiteboard; staging records it so deeper layers can follow
        /// on a companion island.
        public var packWalk: BoardState.PackWalk? {
            get { _box.fields.packWalk }
            set { _cow(); _box.fields.packWalk = newValue }
            _modify { _cow(); yield &_box.fields.packWalk }
        }
        /// A pack's `video` offer.
        public var videoOfIsland: SurfaceID? {
            get { _box.fields.videoOfIsland }
            set { _cow(); _box.fields.videoOfIsland = newValue }
            _modify { _cow(); yield &_box.fields.videoOfIsland }
        }
        /// A screen mockup rendered outside a loop (`render_mockup`).
        public var mockupRender: MockupRender? {
            get { _box.fields.mockupRender }
            set { _cow(); _box.fields.mockupRender = newValue }
            _modify { _cow(); yield &_box.fields.mockupRender }
        }
        public var agentRun: AgentRunStep? {
            get { _box.fields.agentRun }
            set { _cow(); _box.fields.agentRun = newValue }
            _modify { _cow(); yield &_box.fields.agentRun }
        }
        /// Applied when the turn is staged.
        public var brainstorm: BrainstormStep? {
            get { _box.fields.brainstorm }
            set { _cow(); _box.fields.brainstorm = newValue }
            _modify { _cow(); yield &_box.fields.brainstorm }
        }
        /// Two asks in one sentence ("option B, and send it"): applied just before `agentRun`.
        public var agentRunFirst: AgentRunStep? {
            get { _box.fields.agentRunFirst }
            set { _cow(); _box.fields.agentRunFirst = newValue }
            _modify { _cow(); yield &_box.fields.agentRunFirst }
        }
        /// Applied just before `brainstorm`.
        public var brainstormFirst: BrainstormStep? {
            get { _box.fields.brainstormFirst }
            set { _cow(); _box.fields.brainstormFirst = newValue }
            _modify { _cow(); yield &_box.fields.brainstormFirst }
        }
        /// Applied when the turn is staged.
        public var decision: DecisionStep? {
            get { _box.fields.decision }
            set { _cow(); _box.fields.decision = newValue }
            _modify { _cow(); yield &_box.fields.decision }
        }
        /// The skill island section this turn continues instead of a new island; a walk plays its Loop.
        public var skillSection: SkillSection? {
            get { _box.fields.skillSection }
            set { _cow(); _box.fields.skillSection = newValue }
            _modify { _cow(); yield &_box.fields.skillSection }
        }
        /// A reaction to the skill island's explanation; the voice answers it, no gist and no walk.
        public var answersFeedback: Bool {
            get { _box.fields.answersFeedback }
            set { _cow(); _box.fields.answersFeedback = newValue }
            _modify { _cow(); yield &_box.fields.answersFeedback }
        }
        /// A question the quick plan does not cover, queued for the deep run.
        public var queuesForDeepRun: String? {
            get { _box.fields.queuesForDeepRun }
            set { _cow(); _box.fields.queuesForDeepRun = newValue }
            _modify { _cow(); yield &_box.fields.queuesForDeepRun }
        }
        /// The deep run `queuesForDeepRun` is queued for, from the island's own skill run.
        public var queuedForRun: QueuedForRun? {
            get { _box.fields.queuedForRun }
            set { _cow(); _box.fields.queuedForRun = newValue }
            _modify { _cow(); yield &_box.fields.queuedForRun }
        }
        /// A later place decision replaces it; `Decide.plan` writes it into `planNotes` once.
        public var placeLine: String? {
            get { _box.fields.placeLine }
            set { _cow(); _box.fields.placeLine = newValue }
            _modify { _cow(); yield &_box.fields.placeLine }
        }
        /// Stops the board's queued, playing or paused walk before this plan runs.
        public var stopsWalk: Bool {
            get { _box.fields.stopsWalk }
            set { _cow(); _box.fields.stopsWalk = newValue }
            _modify { _cow(); yield &_box.fields.stopsWalk }
        }
        /// Logged as `[canvas] coverage gate op=… <this>`.
        public var coverageDecision: String? {
            get { _box.fields.coverageDecision }
            set { _cow(); _box.fields.coverageDecision = newValue }
            _modify { _cow(); yield &_box.fields.coverageDecision }
        }
        /// One trace line per combined score read.
        public var combinedDecisions: [String] {
            get { _box.fields.combinedDecisions }
            set { _cow(); _box.fields.combinedDecisions = newValue }
            _modify { _cow(); yield &_box.fields.combinedDecisions }
        }
        /// Overrides Jev's `named_format`, e.g. a large answer read as a diagram.
        public var authorFormat: JevAnswers.NamedFormat? {
            get { _box.fields.authorFormat }
            set { _cow(); _box.fields.authorFormat = newValue }
            _modify { _cow(); yield &_box.fields.authorFormat }
        }
        /// A holding line while coverage answers are out; the final plan runs whole.
        public var holdsForFinal: Bool {
            get { _box.fields.holdsForFinal }
            set { _cow(); _box.fields.holdsForFinal = newValue }
            _modify { _cow(); yield &_box.fields.holdsForFinal }
        }
        /// Jev read the spoken request as unfinished: the turn waits silently for more words before it acts.
        public var waitsForRest: Bool {
            get { _box.fields.waitsForRest }
            set { _cow(); _box.fields.waitsForRest = newValue }
            _modify { _cow(); yield &_box.fields.waitsForRest }
        }
        /// The voice must not say the holding line again.
        public var afterHoldingLine: Bool {
            get { _box.fields.afterHoldingLine }
            set { _cow(); _box.fields.afterHoldingLine = newValue }
            _modify { _cow(); yield &_box.fields.afterHoldingLine }
        }
        /// What a turn during a drawing period is. `nil` outside one.
        public var drawingSpeech: DrawingSpeech? {
            get { _box.fields.drawingSpeech }
            set { _cow(); _box.fields.drawingSpeech = newValue }
            _modify { _cow(); yield &_box.fields.drawingSpeech }
        }
        /// Shows light the element in place and move the view only when it is off screen. Whiteboard edit events only.
        public var showsInPlace: Bool {
            get { _box.fields.showsInPlace }
            set { _cow(); _box.fields.showsInPlace = newValue }
            _modify { _cow(); yield &_box.fields.showsInPlace }
        }
        /// From Jev's `which_task`. Islands the turn mints are recorded on the task.
        public var boardTask: BoardTaskRoute? {
            get { _box.fields.boardTask }
            set { _cow(); _box.fields.boardTask = newValue }
            _modify { _cow(); yield &_box.fields.boardTask }
        }
        /// When not the turn's own (an agent run's "go" must not name a task "Go"). `nil`: the turn's words.
        public var taskInstruction: String? {
            get { _box.fields.taskInstruction }
            set { _cow(); _box.fields.taskInstruction = newValue }
            _modify { _cow(); yield &_box.fields.taskInstruction }
        }
        public var taskRouteLine: String? {
            get { _box.fields.taskRouteLine }
            set { _cow(); _box.fields.taskRouteLine = newValue }
            _modify { _cow(); yield &_box.fields.taskRouteLine }
        }
        /// `which_action` show_brief, for a dispatch the voice model makes itself this turn. `nil` outside
        /// `Decide.plan`'s turn rules: the words decide.
        public var modelDispatchReviewAsked: Bool? {
            get { _box.fields.modelDispatchReviewAsked }
            set { _cow(); _box.fields.modelDispatchReviewAsked = newValue }
            _modify { _cow(); yield &_box.fields.modelDispatchReviewAsked }
        }
        /// A look at a task with nothing more specific glides to its area. Not an
        /// instruction, so no `boardTask` route.
        public var showTaskArea: BoardTaskRoute? {
            get { _box.fields.showTaskArea }
            set { _cow(); _box.fields.showTaskArea = newValue }
            _modify { _cow(); yield &_box.fields.showTaskArea }
        }
        /// A list answer on an island; the voice names at most five items.
        public var namesListItems: Bool {
            get { _box.fields.namesListItems }
            set { _cow(); _box.fields.namesListItems = newValue }
            _modify { _cow(); yield &_box.fields.namesListItems }
        }
        /// The island that already answers the request. The voice names it in one short
        /// line, then answers from it.
        public var answeredOn: Address? {
            get { _box.fields.answeredOn }
            set { _cow(); _box.fields.answeredOn = newValue }
            _modify { _cow(); yield &_box.fields.answeredOn }
        }
        /// The guide tour held this turn's work (its trace name); the plan explains it instead.
        public var guideHeldWork: String? {
            get { _box.fields.guideHeldWork }
            set { _cow(); _box.fields.guideHeldWork = newValue }
            _modify { _cow(); yield &_box.fields.guideHeldWork }
        }
        /// A specified new work request released during a tour segment; the tour holds its result until it ends.
        public var guideReleasedWork: String? {
            get { _box.fields.guideReleasedWork }
            set { _cow(); _box.fields.guideReleasedWork = newValue }
            _modify { _cow(); yield &_box.fields.guideReleasedWork }
        }
        /// The tour's guide block says what to say; the voice plan adds no reply-plan lines of its own.
        public var guideSpeaks: Bool {
            get { _box.fields.guideSpeaks }
            set { _cow(); _box.fields.guideSpeaks = newValue }
            _modify { _cow(); yield &_box.fields.guideSpeaks }
        }
        /// A question loop step: the loop owns the reply (`LoopVoice.ownsTurnLine`), never the generic board
        /// lines. Set by `TurnRules.loopPlan` only.
        public var loopSpeaks: Bool {
            get { _box.fields.loopSpeaks }
            set { _cow(); _box.fields.loopSpeaks = newValue }
            _modify { _cow(); yield &_box.fields.loopSpeaks }
        }
        /// "Answer now, go deeper": logged as `two-way decided op=… <this>`.
        public var twoWayDecision: String? {
            get { _box.fields.twoWayDecision }
            set { _cow(); _box.fields.twoWayDecision = newValue }
            _modify { _cow(); yield &_box.fields.twoWayDecision }
        }
        /// The subject of the lookup sent instead of a walk on an uncovered answer; staging marks it in flight
        /// (`PresentationSkillRegistry.noteWalkLookup`).
        public var walkLookup: String? {
            get { _box.fields.walkLookup }
            set { _cow(); _box.fields.walkLookup = newValue }
            _modify { _cow(); yield &_box.fields.walkLookup }
        }
        public var twoWaySubject: String? {
            get { _box.fields.twoWaySubject }
            set { _cow(); _box.fields.twoWaySubject = newValue }
            _modify { _cow(); yield &_box.fields.twoWaySubject }
        }
        /// Answer on the paused or just-ended walk's frame: no amend, no camera move; a paused walk goes on after.
        public var answersOnFrame: BoardState.PausedWalk? {
            get { _box.fields.answersOnFrame }
            set { _cow(); _box.fields.answersOnFrame = newValue }
            _modify { _cow(); yield &_box.fields.answersOnFrame }
        }
        /// Answered now from the held source's passages; the held island gets an `ask-*` section.
        public var sourceAnswer: SourceAnswer? {
            get { _box.fields.sourceAnswer }
            set { _cow(); _box.fields.sourceAnswer = newValue }
            _modify { _cow(); yield &_box.fields.sourceAnswer }
        }
        /// A code source unit written onto the held island from the record (its real hunk), then shown.
        public var showsSourceUnit: SourceUnitShow? {
            get { _box.fields.showsSourceUnit }
            set { _cow(); _box.fields.showsSourceUnit = newValue }
            _modify { _cow(); yield &_box.fields.showsSourceUnit }
        }
        /// While a pack's picture is pending: the island plan used instead when the example form is an
        /// exchange (`ExampleForm.isExchange`).
        public var pictureIfExchange: TurnPlan? {
            get { _box.fields.pictureIfExchange }
            set { _cow(); _box.fields.pictureIfExchange = newValue }
        }

        public struct SourceAnswer: Sendable, Equatable {
            public var island: String?
            /// e.g. `ask-2`.
            public var section: String?
            public var passages: String
            public var hits: [SourceRecord.Hit]
            /// "is it safe to merge"
            public var verdict: Bool
            /// `eq:3,fig:5`.
            public var locatorsLine: String
            public var ms: Int
            /// The turn's id, keying the checked answer the voice speaks and the island shows.
            public var key: String = ""
            public var question: String = ""
            /// An apply question: steps for the person (`#plan`).
            public var applies: Bool = false
            /// The layer this answer adds, named aloud.
            public var layer: String? = nil
            /// Said word for word after a one- or two-sentence answer.
            public var endsOnQuestion: String? = nil
            public init(island: String?, section: String?, passages: String, hits: [SourceRecord.Hit], verdict: Bool,
                        locatorsLine: String, ms: Int) {
                self.island = island
                self.section = section
                self.passages = passages
                self.hits = hits
                self.verdict = verdict
                self.locatorsLine = locatorsLine
                self.ms = ms
            }
            /// `Eq.3:locator,§2:lexical`.
            public var hitsLine: String { SourceRecord.hitsLine(hits) }
        }

        public struct SourceUnitShow: Sendable, Equatable {
            public var island: String
            public var unit: String
            /// `locator` or `lexical`.
            public var by: String
            public init(island: String, unit: String, by: String) {
                self.island = island
                self.unit = unit
                self.by = by
            }
            public var anchor: String { "code-" + unit }
        }

        public init(intent: Intent, pieces: [Piece], placement: Placement, voiceBudget: VoiceBudget,
                    offer: Offer? = nil, actions: [Action] = [], walk: Walk? = nil,
                    grounding: Grounding = .uncovered, source: PlanSource, version: Int,
                    actor: Patch.Actor) {
            _box = _Box(_Fields(intent: intent, pieces: pieces, placement: placement, voiceBudget: voiceBudget, actions: actions, grounding: grounding, source: source, version: version, actor: actor))
            self.intent = intent
            self.pieces = pieces
            self.placement = placement
            self.voiceBudget = voiceBudget
            self.offer = offer
            self.actions = actions
            self.walk = walk
            self.grounding = grounding
            self.source = source
            self.version = version
            self.actor = actor
        }

        /// The trace name of an edit or amend this plan writes; the guide tour holds these during its segments.
        public var documentWrite: String? {
            if case .edit = intent { return intent.traceName }
            for action in actions {
                if case .amend = action { return action.traceName }
            }
            return nil
        }

        /// `key=value` in a fixed order: version source intent placement budget actor pieces actions offer walk grounding.
        public var traceLine: String {
            let channels = pieces.isEmpty ? "none" : pieces.map(\.channel).joined(separator: ",")
            let actionNames = actions.isEmpty ? "none" : actions.map(\.traceName).joined(separator: ",")
            return "turnplan version=\(version) source=\(source.traceName) intent=\(intent.traceName)"
                + " placement=\(placement.traceName) budget=\(voiceBudget.traceName)"
                + " actor=\(actor.traceName) pieces=\(channels) actions=\(actionNames)"
                + " offer=\(offer?.kind.traceName ?? "none")"
                + " walk=\(walk.map { "\($0.root.traceName):\($0.steps.count)" } ?? (skillSection?.walksLoop == true ? "step" : "none"))"
                + " grounding=\(grounding.rawValue)"
                + (specificUncovered ? " specific_uncovered" : "")
                + (showPick.map { " pick=\($0.traceName)" } ?? "")
                + (report.map { " report=\($0.traceName)" } ?? "")
                + (holdsForFinal ? " holds_for_final" : "")
                + (waitsForRest ? " waits_for_rest" : "")
                + (namesListItems ? " names_list" : "")
                + (guideHeldWork.map { " guide_held_work=\($0)" } ?? "")
                + (guideReleasedWork.map { " guide_released_work=\($0)" } ?? "")
                + (guideSpeaks ? " guide_speaks" : "")
                + (loopSpeaks ? " loop_speaks" : "")
                + (answersOffer.map { " answers_offer=\($0.rawValue)" } ?? "")
                + (answersFeedback ? " feedback" : "")
                + (stopsWalk ? " stops_walk" : "")
                + (answersOnFrame.map { " frame_answer=\($0.traceName)" } ?? "")
                + (mockupRender.map { " render_mockup=\($0.traceName)" } ?? "")
        }

        /// An answer or instructed edit written into an existing island has one answerer,
        /// the island writer; the voice only acknowledges it.
        public var writerAnswers: Bool {
            guard voiceBudget == .oneAcknowledgingLine, case .amend = placement else { return false }
            switch intent {
            case .answer, .edit(_, .instruct): return true
            default: return false
            }
        }

        public var answersOnIsland: Bool {
            switch placement {
            case .newIsland, .amend: return true
            case .none: return pieces.contains { if case .island = $0.content { true } else { false } }
            }
        }

        /// The set pick, else strong for one block or part, weak for a whole island.
        public var showPick: ShowPick? {
            guard case let .show(address) = intent else { return nil }
            if let pick { return pick }
            return address.part == nil ? ShowPick(.weak, "whole island") : ShowPick(.strong, "a part named directly")
        }
    }

    /// Strong: the person named it and Canvas found it. Weak: a guess.
    public struct ShowPick: Sendable, Equatable {
        public enum Strength: String, Sendable, Equatable { case strong, weak }
        public var strength: Strength
        public var reason: String

        public init(_ strength: Strength, _ reason: String) {
            self.strength = strength
            self.reason = reason
        }

        public var traceName: String { "\(strength.rawValue)(\(reason))" }
    }

    /// `one_reading` level 2 or 3.
    public enum Reading: String, Sendable, Equatable {
        /// The voice says in a few words which reading it took.
        case likely
        case clear
    }

    // MARK: - Thresholds

    /// Every cut `plan()` reads, and nowhere else.
    public struct Thresholds: Sendable, Equatable {
        public var requestIntelligible: Double
        public var choiceConfidenceFloor: Double
        /// `needs_work` from this up to `needsWork` is the unsure band: Canvas asks whether to send an agent.
        public var needsWorkOffer: Double
        public var needsWork: Double
        public var taskSpecified: Double
        /// A refine needs `task_action` this sure: replacing a task cancels work already asked for.
        public var continuesRunningTask: Double
        /// For a `cancel` or `stop` of an open task.
        public var stopsRunningTask: Double
        /// On the pass after a recall.
        public var explicitBackgroundAction: Double
        public var acceptsPendingOffer: Double
        /// At or below this is a no; between the two the offer stays held.
        public var declinesPendingOffer: Double
        public var collaborateOnBoard: Double
        /// A level 1–5 (`JevAnswers.Score.level`): at or above this the answer gets other pieces.
        public var answerSizeIslandFrom: Double
        public var needsBoardMemory: Double
        /// Wait for Jev while a caret is active; on timeout the voice asks "add that, or change it?".
        public var caretWaitCap: TimeInterval
        public var unsureBand: UnsureBandChoice
        /// "Browse websites by voice" is experimental, off by default.
        public var browsesWebByVoice = false
        /// Ends a dispatch on "Want a map of it too?".
        public var reviewsPullRequestCut = 0.6
        /// With a skill island on the board, routes the turn as feedback on it.
        public var explanationFeedbackCut = 0.6
        public var processSteps: Int
        /// Share of content words a place label must match to be the subject already on the board (shown, not redrawn).
        public var boardSubjectMatch: Double = 0.6
        /// Wait for Jev's final before starting on the pause plan; with none to
        /// start on, up to `DecideProcessor.jevFailCap`.
        public var finalWaitCap: TimeInterval = 1.0
        /// Walks read 0.90+, false walks 0.76–0.83. Re-check: the question was widened since; re-run on a pinned Jev.
        public var wantsWalkCut: Double = 0.9
        /// With `subject_on_board` at its cut.
        public var walkSubjectCut: Double = 0.6
        /// Stop wins over `turn_kind` ("Stop the agent." scored stop 1.0, do_work 0.42).
        public var controlStopCut: Double = 0.8
        /// Resize wins over `turn_kind` and never goes to a task.
        public var controlResizeCut: Double = 0.8
        /// Server control wins over `turn_kind` and never goes to a task ("restart the server" once went to the agent).
        public var controlServeCut: Double = 0.8
        /// Browser confidence (lowest of `wants_website`, `url_known`, `best_route`)
        /// opens a tab; operate-page confidence sends the work to an agent.
        public var browserAct: Double = 0.7
        /// From this up to `browserAct`, with its route on top, Canvas asks. Below it the turn is read as usual.
        public var browserAsk: Double = 0.4
        /// `agent_can_start` at or above this, or unanswered, opens the agent run. J3 starting act cut; no eval set.
        public var agentStartsAct: Double = 0.7
        /// From this up to `agentStartsAct` Bicycle asks; below it the brainstorm
        /// opens. No eval set.
        public var agentStartsAsk: Double = 0.4
        /// Approval phase only; "sounds good" must not pass. A guess, no eval set.
        public var brainstormApprove: Double = 0.8
        /// `answers_question` (or the move's `answer` ≥ this and ≥ `other`) records the words as the answer.
        /// J3 skip cut: a wrong answer is cheap. A guess, no eval set.
        public var loopAnswer: Double = 0.3
        /// The move's send option (J2) sends the brief now; open questions take Bicycle's picks. J3 act cut, a
        /// send is costly. A guess, no eval set.
        public var loopSend: Double = 0.7
        /// `says_wait` holds the loop. A wrong wait is cheap, so under J3's act cut. A guess, no eval set.
        public var loopWait: Double = 0.6
        /// P(level 2) + P(level 3) of `enough_to_start` above this offers the send. No eval set (J5); logged as `[canvas loop-enough]`.
        public var loopEnoughCut: Double = 0.75
        /// P(act) of `person_act` at or above this lets a skill step act; below, it is held as an offer.
        /// J3 act cut, no eval set (J5); logged as `[canvas person-act]`.
        public var personActCut: Double = 0.7
        /// 1 - P(none) of `decided_by` drops a refill question to Left to the builder. J3 act cut, a wrong drop
        /// is cheap. A guess, no eval set (J5); logged as `[canvas brainstorm-decided]`.
        public var brainstormDecidedCut: Double = 0.7
        /// P(true) of `request_answers` drops a new question the request already answers. J3 act cut, no eval set (J5);
        /// logged on `[canvas brainstorm-decided]`.
        public var brainstormRequestAnsweredCut: Double = 0.7
        /// Answered questions before `enough_to_start` is asked. A count.
        public var loopEnoughAfter: Int = 5
        /// The hard cap of answered questions; a person's stress test lifts it.
        public var loopQuestionCap: Int = 10
        /// Stop+cancel share from this up to `stopsRunningTask` asks; so does a stop
        /// with no task named.
        public var stopsRunningTaskAsk: Double = 0.3
        /// Eval run 3: 11/11 walks; the failing turn scored 0.25.
        public var subjectOnBoardCut: Double = 0.4
        /// Jev's top `target` below the choice floor is a guess at an island only at or above this, and above `none`.
        public var islandGuessFloor: Double = 0.4
        /// A passage the voice received goes to the author when "needed to answer" reaches this.
        public var authorPassageCut: Double = 0.5
        /// `one_reading` (0…3) below this asks: below 0.5 to say it again, else which reading.
        public var oneReadingAskBelow: Double = 1.5
        /// Below this Canvas asks between the top two parts.
        public var editPartConfidence: Double = 0.6
        /// Below this, on a covered respond turn about the project, the voice says what the context supports and a lookup is sent.
        public var answerInContextCut: Double = 0.5
        /// A respond turn gets an island beside the voice.
        public var visualNeedsImagesCut: Double = 0.5
        /// The same, for `explanation_need` (0 to 4).
        public var visualExplanationNeedCut: Double = 1.0
        /// A support way (comparison, code) is added at or above this U.
        public var explainWayCostLine: Double = 0.25
        /// Main way included.
        public var explainWayMaxPieces: Int = 3
        /// When a walked way has no process, the island takes the best way needing no example at or above this. No eval set.
        public var explainWayFallbackCut: Double = 0.5
        /// `named_picture` on a main-way kind makes it the main way. Eval: r10/r11-named-picture-eval.
        public var namedPictureCut: Double = 0.7
        /// `you_can_change_it` at or above this walks on the whiteboard; below, on an island.
        public var explainWayPlaceCut: Double = 0.6
        /// On a pack that may use the whiteboard but is not whiteboard-first, `on_data_structure` lets it take the picture.
        /// No eval set.
        public var learnWhiteboardCut: Double = 0.5
        /// `on_data_structure` on a concept follow-up: at or above this, a whiteboard walk; from `askDrawLow`, ask;
        /// below, voice only. Provisional J3 bands; no eval set.
        public var askDrawHigh: Double = 0.70
        /// See `askDrawHigh`. PROVISIONAL.
        public var askDrawLow: Double = 0.30
        /// Held pack's `skill` and `pack_layer` probabilities both reach this. J3 starting act cut, a guess; no eval set.
        public var packFollowUpCut: Double = 0.7
        public var continuesSubjectCut: Double = 0.7
        /// Explains as a process even when `answer_shape` is not process.
        public var explainWayGate: Double = 0.5
        /// A `drawing_speech` addressing Canvas gets a reply now; below, kept as context.
        public var drawingSpeechReplyCut: Double = 0.6
        /// `see_thing` writes a label beside the paused step; cheap and cleared on resume, so no ask band. No eval set.
        public var frameAnswerSeeCut: Double = 0.4
        /// On a PR pack turn the ready code map shows first (`codeMapFirst()`). No eval set.
        public var codeMapFirstCut: Double = 0.6
        /// `target` none and `thing_on_board` none on an `answer_source` model turn: always a new island.
        public var nothingOnBoardCut: Double = 0.8
        /// A drawing-period turn read as respond or do_work (and intelligible) gets a reply whatever `drawing_speech` scored.
        public var drawingRequestCut: Double = 0.8
        /// A top-choice join below this, with the task's agent running, asks "add to it or start new?".
        public var whichTaskCut: Double = 0.5
        /// Below this, or unanswered, a lookup is read-only. J3 starting act cut; no eval set. Not in dev-mode settings.
        public var changesProjectCut: Double = 0.7
        /// The pack layer asks when its top two are closer than this. No eval set.
        public var whichActionMargin: Double = 0.20
        /// The work bar when the unsure-band setting is "send" (`Decide.workBar`). No eval set.
        public var workShareAsk: Double = 0.40
        /// The work bar: a pooled work share at or above this starts the work. No eval set.
        public var workShareAct: Double = 0.70
        /// Top two places of `named_place` on different surfaces closer than this, the top under `placeTieCeiling`, ask where.
        /// Eval: round-b-jev-eval-2026-11-30/place-cases.json.
        public var placeTieMargin: Double = 0.10
        /// The top must be under this for a tie to ask. Eval as `placeTieMargin`.
        public var placeTieCeiling: Double = 0.70
        /// `follows_up`'s top place at or above this takes the follow-up; below, the picture's home decides. Eval as `placeTieMargin`.
        public var followUpFloor: Double = 0.5
        /// `same_answer`'s top island at or above this: the answer is already there; the view moves to it.
        /// Provisional: no eval set for the turn-call question.
        public var sameAnswerCut: Double = 0.5
        /// Two islands of `named_place` or `follows_up` this close, top under `placeTieCeiling`, ask which.
        /// Eval as `placeTieMargin`.
        public var islandTieMargin: Double = 0.20
        /// `fidelity` at or above this draws the real screen from code; below, the
        /// flow's steps. J3 starting act cut; no eval set.
        public var mockupFidelityCut: Double = 0.7
        /// Each combined score acts at its act cut and asks (island score: decides)
        /// from its ask cut. Read only on turns every other rule left to the default.
        public var visualAct: Double = 0.55
        public var visualAsk: Double = 0.30
        public var islandAct: Double = 0.70
        public var islandAsk: Double = 0.45
        public var aboutProjectAct: Double = 0.70
        public var aboutProjectAsk: Double = 0.45
        public var walkIslandAct: Double = 0.70
        public var walkIslandAsk: Double = 0.45
        public var runningTaskAct: Double = 0.70
        public var runningTaskAsk: Double = 0.45
        /// 
        public var briefReview: BriefReviewPolicy = .shipped

        public init(requestIntelligible: Double, choiceConfidenceFloor: Double, needsWorkOffer: Double,
                    needsWork: Double, taskSpecified: Double, continuesRunningTask: Double,
                    stopsRunningTask: Double, explicitBackgroundAction: Double, acceptsPendingOffer: Double,
                    declinesPendingOffer: Double, collaborateOnBoard: Double, answerSizeIslandFrom: Double,
                    needsBoardMemory: Double, caretWaitCap: TimeInterval, unsureBand: UnsureBandChoice = .answer,
                    processSteps: Int = 5) {
            self.requestIntelligible = requestIntelligible
            self.choiceConfidenceFloor = choiceConfidenceFloor
            self.needsWorkOffer = needsWorkOffer
            self.needsWork = needsWork
            self.taskSpecified = taskSpecified
            self.continuesRunningTask = continuesRunningTask
            self.stopsRunningTask = stopsRunningTask
            self.explicitBackgroundAction = explicitBackgroundAction
            self.acceptsPendingOffer = acceptsPendingOffer
            self.declinesPendingOffer = declinesPendingOffer
            self.collaborateOnBoard = collaborateOnBoard
            self.answerSizeIslandFrom = answerSizeIslandFrom
            self.needsBoardMemory = needsBoardMemory
            self.caretWaitCap = caretWaitCap
            self.unsureBand = unsureBand
            self.processSteps = processSteps
        }

        public static let shipped = Thresholds(
            requestIntelligible: 0.5,
            choiceConfidenceFloor: 0.5,
            needsWorkOffer: 0.40,
            needsWork: 0.70,
            taskSpecified: 0.5,
            continuesRunningTask: 0.6,
            stopsRunningTask: 0.5,
            explicitBackgroundAction: 0.5,
            acceptsPendingOffer: 0.5,
            declinesPendingOffer: 0.2,
            collaborateOnBoard: 0.6,
            answerSizeIslandFrom: 2.5,
            needsBoardMemory: 0.5,
            caretWaitCap: 1.6)

        /// Refine, cancel and stop keep their own bars, never the lower choice floor; new and confirm use the floor.
        public func taskActionCut(_ action: TaskAction) -> Double {
            switch action {
            case .refine: continuesRunningTask
            // A reroute drops the run and starts another: the stop bar.
            case .cancel, .stop, .reroute: stopsRunningTask
            case .new, .confirm: choiceConfidenceFloor
            }
        }

        public func isLargeAnswer(_ size: JevAnswers.Score) -> Bool {
            size.level >= answerSizeIslandFrom
        }

        public func cuts(_ score: CombinedScore) -> (act: Double, ask: Double) {
            switch score {
            case .visual: (visualAct, visualAsk)
            case .islandOrSpoken: (islandAct, islandAsk)
            case .aboutProject: (aboutProjectAct, aboutProjectAsk)
            case .walkIsland: (walkIslandAct, walkIslandAsk)
            case .runningTask: (runningTaskAct, runningTaskAsk)
            }
        }
    }

    /// Related answers combined by noisy-OR, `1 − Π(1 − pᵢ)`, so answers that each
    /// miss their cut can decide together.
    public enum CombinedScore: String, Sendable, CaseIterable {
        /// named_place whiteboard, named_format diagram, collaborate_on_board.
        case visual
        /// named_place island, answer_size.
        case islandOrSpoken = "island_or_spoken"
        /// needs_board_memory, subject_on_board.
        case aboutProject = "about_project"
        /// walk_subject, subject_on_board.
        case walkIsland = "walk_island"
        /// which_task, task_action refine, continues_running_task.
        case runningTask = "running_task"
    }

    /// How a turn's words arrived: set once where they arrive (mic, chat composer, a press) and carried on
    /// `UserTurnFrame`, `LLMRequestFrame` and `Turn`. A press that answers an open ask carries the ask's id
    /// beside it as `askID`, so the raw values stay stable for traces and saved records.
    public enum TurnSource: String, Sendable, Equatable, Codable {
        case speech
        case typed
        /// Clicks are turns. Rules that need only the board (a step click) read this.
        case click

        /// The person reads the reply: typed words always, a press when no voice plays it.
        public func readsReply(voiceLive: Bool) -> Bool { self == .typed || (self == .click && !voiceLive) }
    }

    public struct Turn: Sendable, Equatable {
        public var id: UUID
        public var text: String
        public var by: Patch.Actor
        public var source: TurnSource
        /// What was selected or clicked when the turn was said.
        public var anchors: [Address]
        public var at: Date
        /// The island whose follow-up this is; it never counts as answering the turn.
        public var origin: SurfaceID? = nil
        /// The ask button this turn pressed.
        public var pressed: AskPress? = nil

        /// No default `id`: the pause and final plans of one turn must share it (reserved addresses derive from it).
        public init(id: UUID, text: String, by: Patch.Actor = .localPerson,
                    source: TurnSource = .speech, anchors: [Address] = [], at: Date = Date(),
                    origin: SurfaceID? = nil, pressed: AskPress? = nil) {
            self.origin = origin
            self.pressed = pressed
            self.id = id
            self.text = text
            self.by = by
            self.source = source
            self.anchors = anchors
            self.at = at
        }

        public var typed: Bool { source == .typed }
    }

    /// A finished task's result: one spoken notice, what the agent learned, and what it changed and why.
    public struct Report: Sendable, Equatable {
        public struct Change: Sendable, Equatable {
            public var address: Address
            public var why: String

            public init(address: Address, why: String) {
                self.address = address
                self.why = why
            }
        }

        public enum Outcome: Sendable, Equatable {
            case finished
            case failed
        }

        public var task: UUID?
        public var notice: String
        /// The notice goes to them.
        public var requestedBy: Patch.Actor
        /// Not spoken with the notice.
        public var claims: [Claim]
        /// Not spoken with the notice.
        public var changes: [Change]
        public var outcome: Outcome
        /// The agent stopped before an outside action to ask instead.
        public var consent: ConsentRequest?
        /// The agent's answer about a condition the person put on a yes.
        public var consentCondition: ConsentConditionResult?
        /// What git shows the run changed, tests run, whether it reported (`RunMeasurement.summary`).
        public var measured: String? = nil

        public init(task: UUID?, notice: String, requestedBy: Patch.Actor = .localPerson,
                    claims: [Claim] = [], changes: [Change] = [], outcome: Outcome = .finished,
                    consent: ConsentRequest? = nil, consentCondition: ConsentConditionResult? = nil) {
            self.consentCondition = consentCondition
            self.task = task
            self.notice = notice
            self.requestedBy = requestedBy
            self.claims = claims
            self.changes = changes
            self.outcome = outcome
            self.consent = consent
        }
    }

    public enum Event: Sendable, Equatable {
        case report(Report, Urgency)
        case change(Address, by: Patch.Actor, ChangeKind, Urgency)
        case alert(String, Urgency)
        /// `id` is `ConsentCoordinator.Consent.id`; the question is filed under it so an answer from another
        /// surface can cut it.
        case consent(task: UUID?, Effect, question: String, Urgency, id: String? = nil)
        /// A PR pasted with no words for the paste wait; the voice opens from the skill's goals.
        case pastedPullRequest(PullRequestRef)
        /// A pull request on the board got a new head from the web host; `commits` is how many are new. Never sent on the Mac.
        case pullRequestUpdated(PullRequestRef, commits: Int)
    }

    public enum DecideInput: Sendable, Equatable {
        /// `previous` is the plan already made at an earlier moment (the pause plan when this is the final).
        case turn(Turn, JevAnswers?, moment: PlanSource, previous: TurnPlan?)
        case event(Event)
    }

    // MARK: - Board state

    /// A turn during a drawing period.
    public enum DrawingSpeech: Sendable, Equatable {
        /// Thinking aloud or talking to someone else: no reply; the words wait for the period's end.
        case keptAsContext(String)
        /// Replies now, covering the edits waiting.
        case answered(String)
    }

    public struct BoardState: Sendable, Equatable {
        // One copy-on-write box, so the value is one pointer wide: at full size, debug builds overflowed a thread's stack.
        struct _Fields: Sendable, Equatable {
            var previewSelection: PreviewSelection? = nil
            var islandInView: SurfaceID?
            var subjectIsland: SurfaceID?
            var subjectBlocks: [Address]
            var flowWalks: [SurfaceID: [Address]] = [:]
            var places: [Place]
            var visualSurfaces: Set<SurfaceID> = []
            var latestDrawing: Address? = nil
            var parts: [Place] = []
            var followUps: [SurfaceID: [String]] = [:]
            var placeStep: Address?
            var partsOf: Address?
            var openTasks: [OpenTask]
            var boardTasks: [BoardTask] = []
            var walks: WalkStacks
            var caret: Address?
            var pendingOffer: PendingOffer?
            var finishedAnswer: Address?
            var recentlyFinishedTask: Bool = false
            var recentlyFinishedTaskID: UUID?
            var earlierRequest: String?
            var mergedRequest: String?
            var justMadeRequest: UUID?
            var speaking: Bool = false
            var reports: [ReportEntry] = []
            var guideLine: String?
            var guideTour: Bool = false
            var guideHoldsSideEffects: Bool = false
            var editNotes: [Address: String] = [:]
            var drawingPeriod: Bool = false
            var drawingWords: [String] = []
            var pullRequest: PullRequestInPlay?
            var skillIsland: SkillIsland?
            var pausedWalk: PausedWalk?
            var exampleSteps: [String] = []
            var islandExample: IslandExample?
            var exampleRecord: ExampleRecord?
            var walkedExamples: [SurfaceID: ExampleRecord] = [:]
            var exampleSpent: Set<String> = []
            var documentInPlay: String?
            var agentRun: AgentRunSession? = nil
            var agentRunWork: WorkRun? = nil
            var brainstorm: BrainstormSession? = nil
            var decision: DecisionSession? = nil
            var pendingOfferHeldAt: Date? = nil
            var codebaseInPlay: String?
            var hasProjectFolder: Bool = true
            var source: SourceRecord?
            var packWalk: PackWalk?
            var deepRunSubjects: Set<String> = []
            var deepRunsWorking: Set<String> = []
            var walkLookupsWorking: Set<String> = []
            var changeReportSubject: String? = nil
            var drawDeclinedSubject: String? = nil
            var ready: [ReadyItem] = []
            var openingSubject: String?
            var openingRevision: String = ""
            var openingDiff: String = ""
            var openingGiven: Bool = false
            var hasSpokenGist: Bool = false
            var spokenGist: String?
            var userScene: String?
            var planHasWalk: Bool = false
            var laserSendsImage: Bool = false
            var codeLook: CodeLook?
            var notepad: String?
            var topic: String?
            var previewProjects: [SurfaceID: String] = [:]
            var servedIslands: [ServedIsland] = []
            var subjectCode: SubjectCode?
            var whiteboardSelected: Bool = false
            var workflowPending: Bool = false
            var workflowCompiling: Bool = false
            var workflowQuestion: String?
            var workflowRunning: Bool = false
            var savedWorkflowNames: [String] = []
            var editables: [EditableSurface] = []
            var writingFocus: SurfaceID?
            var highlight: Address?
            var highlightText: String?
            var capabilities: CapabilityFlags = .mac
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

        /// What a person calls a block when they ask to see it.
        public enum Structure: String, Sendable, Equatable, Codable {
            case diagram, table, list
        }

        public struct Place: Sendable, Equatable, Codable {
            public enum Kind: String, Sendable, Equatable, Codable {
                case island, block, whiteboardElement
                case control
            }

            /// The key the `target` question lists it under.
            public var key: String
            public var address: Address
            /// "the overview", "the BFS diagram".
            public var label: String
            public var kind: Kind
            /// For a `.control` on a walk; `nil` is a plain "next".
            public var control: WalkControl?
            /// A list item's list, a grouped shape's group, a node's diagram. `nil` directly under its surface.
            public var parent: Address?
            public var structure: Structure?
            /// An island an answer can be written into (`IslandDocument.takesAnswer`).
            public var takesAnswer: Bool

            public init(key: String, address: Address, label: String, kind: Kind, control: WalkControl? = nil,
                        parent: Address? = nil, structure: Structure? = nil, takesAnswer: Bool = false) {
                self.takesAnswer = takesAnswer
                self.key = key
                self.address = address
                self.label = label
                self.kind = kind
                self.control = control
                self.parent = parent
                self.structure = structure
            }

            /// A whole drawing, listed beside the islands; addressed by its first box in arrow order.
            public var isDrawing: Bool { kind == .whiteboardElement && structure == .diagram }

            /// In reading order.
            public static func drawingKey(_ number: Int) -> String { "drawing-\(number)" }
        }

        public struct OpenTask: Sendable, Equatable, Codable {
            public var id: UUID
            /// The key the `open_task` question lists it under.
            public var key: String
            public var brief: String
            /// So an anchored turn reaches it.
            public var anchors: [Address]
            /// So Jev can tie the agent to the person's task.
            public var taskLabel: String?

            public init(id: UUID, key: String, brief: String, anchors: [Address] = [], taskLabel: String? = nil) {
                self.taskLabel = taskLabel
                self.id = id
                self.key = key
                self.brief = brief
                self.anchors = anchors
            }
        }

        /// As Heard recorded it played. A nudge that was cut or never played leaves none.
        public typealias PendingOffer = Offer

        /// So a spoken "restart the server" picks the island without asking.
        public struct ServedIsland: Sendable, Equatable, Codable {
            public enum State: String, Sendable, Equatable, Codable {
                /// Nothing was started for it since launch.
                case notStarted
                /// Crashed, failed, stopped, or alive but not answering.
                case down
                case up
            }

            public var surface: SurfaceID
            public var title: String
            public var state: State
            /// An open-slide deck: pages and presents by voice.
            public var isDeck: Bool
            /// Besides Start, Stop and Restart. "Check again" is `.retry`.
            public var buttons: [Decide.ServeControl]

            public init(surface: SurfaceID, title: String, state: State, isDeck: Bool = false,
                        buttons: [Decide.ServeControl] = []) {
                self.surface = surface
                self.title = title
                self.state = state
                self.isDeck = isDeck
                self.buttons = buttons
            }
        }

        public var previewSelection: PreviewSelection? {
            get { _box.fields.previewSelection }
            set { _cow(); _box.fields.previewSelection = newValue }
            _modify { _cow(); yield &_box.fields.previewSelection }
        }
        public var islandInView: SurfaceID? {
            get { _box.fields.islandInView }
            set { _cow(); _box.fields.islandInView = newValue }
            _modify { _cow(); yield &_box.fields.islandInView }
        }
        /// The island the previous voice turn created: the next turn's default subject.
        public var subjectIsland: SurfaceID? {
            get { _box.fields.subjectIsland }
            set { _cow(); _box.fields.subjectIsland = newValue }
            _modify { _cow(); yield &_box.fields.subjectIsland }
        }
        /// In document order, so a walk can be built on the first "next".
        public var subjectBlocks: [Address] {
            get { _box.fields.subjectBlocks }
            set { _cow(); _box.fields.subjectBlocks = newValue }
            _modify { _cow(); yield &_box.fields.subjectBlocks }
        }
        /// Flowchart boxes in arrow order (after their inbound boxes, ties by position).
        public var flowWalks: [SurfaceID: [Address]] {
            get { _box.fields.flowWalks }
            set { _cow(); _box.fields.flowWalks = newValue }
            _modify { _cow(); yield &_box.fields.flowWalks }
        }
        public var places: [Place] {
            get { _box.fields.places }
            set { _cow(); _box.fields.places = newValue }
            _modify { _cow(); yield &_box.fields.places }
        }
        /// Surfaces holding a visual answer Bicycle made. Only these cover a question.
        public var visualSurfaces: Set<SurfaceID> {
            get { _box.fields.visualSurfaces }
            set { _cow(); _box.fields.visualSurfaces = newValue }
            _modify { _cow(); yield &_box.fields.visualSurfaces }
        }
        /// The drawing Canvas drew or changed last; "walk me through it" means this.
        public var latestDrawing: Address? {
            get { _box.fields.latestDrawing }
            set { _cow(); _box.fields.latestDrawing = newValue }
            _modify { _cow(); yield &_box.fields.latestDrawing }
        }
        /// Not places: offered only when a show walks into an island.
        public var parts: [Place] {
            get { _box.fields.parts }
            set { _cow(); _box.fields.parts = newValue }
            _modify { _cow(); yield &_box.fields.parts }
        }
        /// A turn whose words are one of them is that island's follow-up.
        public var followUps: [SurfaceID: [String]] {
            get { _box.fields.followUps }
            set { _cow(); _box.fields.followUps = newValue }
            _modify { _cow(); yield &_box.fields.followUps }
        }
        /// Set for the place-step call: `target` then offers the place's own blocks and parts.
        public var placeStep: Address? {
            get { _box.fields.placeStep }
            set { _cow(); _box.fields.placeStep = newValue }
            _modify { _cow(); yield &_box.fields.placeStep }
        }
        /// The island the pause plan chose to show; the final call asks `names_part` and `which_part` over it.
        public var partsOf: Address? {
            get { _box.fields.partsOf }
            set { _cow(); _box.fields.partsOf = newValue }
            _modify { _cow(); yield &_box.fields.partsOf }
        }
        public var openTasks: [OpenTask] {
            get { _box.fields.openTasks }
            set { _cow(); _box.fields.openTasks = newValue }
            _modify { _cow(); yield &_box.fields.openTasks }
        }
        /// Least recently updated first.
        public var boardTasks: [BoardTask] {
            get { _box.fields.boardTasks }
            set { _cow(); _box.fields.boardTasks = newValue }
            _modify { _cow(); yield &_box.fields.boardTasks }
        }
        public var walks: WalkStacks {
            get { _box.fields.walks }
            set { _cow(); _box.fields.walks = newValue }
            _modify { _cow(); yield &_box.fields.walks }
        }
        public var caret: Address? {
            get { _box.fields.caret }
            set { _cow(); _box.fields.caret = newValue }
            _modify { _cow(); yield &_box.fields.caret }
        }
        public var pendingOffer: PendingOffer? {
            get { _box.fields.pendingOffer }
            set { _cow(); _box.fields.pendingOffer = newValue }
            _modify { _cow(); yield &_box.fields.pendingOffer }
        }
        /// So an uncovered turn points at it instead of guessing.
        public var finishedAnswer: Address? {
            get { _box.fields.finishedAnswer }
            set { _cow(); _box.fields.finishedAnswer = newValue }
            _modify { _cow(); yield &_box.fields.finishedAnswer }
        }
        /// Within the follow-up window, so "Yes, do it." refers back to it.
        public var recentlyFinishedTask: Bool {
            get { _box.fields.recentlyFinishedTask }
            set { _cow(); _box.fields.recentlyFinishedTask = newValue }
            _modify { _cow(); yield &_box.fields.recentlyFinishedTask }
        }
        /// A refine carries it, so it never reaches another running task.
        public var recentlyFinishedTaskID: UUID? {
            get { _box.fields.recentlyFinishedTaskID }
            set { _cow(); _box.fields.recentlyFinishedTaskID = newValue }
            _modify { _cow(); yield &_box.fields.recentlyFinishedTaskID }
        }
        /// The previous turn's unsent work request; "dispatch an agent for it" sends it.
        public var earlierRequest: String? {
            get { _box.fields.earlierRequest }
            set { _cow(); _box.fields.earlierRequest = newValue }
            _modify { _cow(); yield &_box.fields.earlierRequest }
        }
        /// An unfinished turn merged ahead of this one; "Also include …" continues it.
        public var mergedRequest: String? {
            get { _box.fields.mergedRequest }
            set { _cow(); _box.fields.mergedRequest = newValue }
            _modify { _cow(); yield &_box.fields.mergedRequest }
        }
        /// The task id of a request made within the attach window; continuing words go to its brief or task.
        public var justMadeRequest: UUID? {
            get { _box.fields.justMadeRequest }
            set { _cow(); _box.fields.justMadeRequest = newValue }
            _modify { _cow(); yield &_box.fields.justMadeRequest }
        }
        /// A bare "stop" is then about the speech, not a running task.
        public var speaking: Bool {
            get { _box.fields.speaking }
            set { _cow(); _box.fields.speaking = newValue }
            _modify { _cow(); yield &_box.fields.speaking }
        }
        /// Newest first, at most `Decide.maxReports`.
        public var reports: [ReportEntry] {
            get { _box.fields.reports }
            set { _cow(); _box.fields.reports = newValue }
            _modify { _cow(); yield &_box.fields.reports }
        }
        /// The exact line a fixed tour beat says; the plan says it and calls no model.
        public var guideLine: String? {
            get { _box.fields.guideLine }
            set { _cow(); _box.fields.guideLine = newValue }
            _modify { _cow(); yield &_box.fields.guideLine }
        }
        /// What the host can do; Decide never plans what is absent. `.mac` unless the host says otherwise.
        public var capabilities: CapabilityFlags {
            get { _box.fields.capabilities }
            set { _cow(); _box.fields.capabilities = newValue }
            _modify { _cow(); yield &_box.fields.capabilities }
        }
        public var guideTour: Bool {
            get { _box.fields.guideTour }
            set { _cow(); _box.fields.guideTour = newValue }
            _modify { _cow(); yield &_box.fields.guideTour }
        }
        /// A plan that would open a document, tab, file or server is held as work is (`Decide.guideHeldWork`).
        public var guideHoldsSideEffects: Bool {
            get { _box.fields.guideHoldsSideEffects }
            set { _cow(); _box.fields.guideHoldsSideEffects = newValue }
            _modify { _cow(); yield &_box.fields.guideHoldsSideEffects }
        }
        /// So the change plan can say what changed (a deleted element is no longer a place).
        public var editNotes: [Address: String] {
            get { _box.fields.editNotes }
            set { _cow(); _box.fields.editNotes = newValue }
            _modify { _cow(); yield &_box.fields.editNotes }
        }
        /// A spoken turn gets a reply only when `drawing_speech` says it addressed Canvas.
        public var drawingPeriod: Bool {
            get { _box.fields.drawingPeriod }
            set { _cow(); _box.fields.drawingPeriod = newValue }
            _modify { _cow(); yield &_box.fields.drawingPeriod }
        }
        /// Oldest first.
        public var drawingWords: [String] {
            get { _box.fields.drawingWords }
            set { _cow(); _box.fields.drawingWords = newValue }
            _modify { _cow(); yield &_box.fields.drawingWords }
        }
        /// Filled for that turn only; Jev reads it with its size to decide `change_map`.
        public var pullRequest: PullRequestInPlay? {
            get { _box.fields.pullRequest }
            set { _cow(); _box.fields.pullRequest = newValue }
            _modify { _cow(); yield &_box.fields.pullRequest }
        }
        /// Drawn or being written.
        public var skillIsland: SkillIsland? {
            get { _box.fields.skillIsland }
            set { _cow(); _box.fields.skillIsland = newValue }
            _modify { _cow(); yield &_box.fields.skillIsland }
        }
        /// Paused, or just ended with its last frame on screen; a question is answered on that frame.
        public var pausedWalk: PausedWalk? {
            get { _box.fields.pausedWalk }
            set { _cow(); _box.fields.pausedWalk = newValue }
            _modify { _cow(); yield &_box.fields.pausedWalk }
        }
        /// Each step's narration, so the voice says nothing about the example beyond them.
        public var exampleSteps: [String] {
            get { _box.fields.exampleSteps }
            set { _cow(); _box.fields.exampleSteps = newValue }
            _modify { _cow(); yield &_box.fields.exampleSteps }
        }
        /// The skill island's checked exchange record its walk was compiled from (`ExchangeRecordStore`).
        public var islandExample: IslandExample? {
            get { _box.fields.islandExample }
            set { _cow(); _box.fields.islandExample = newValue }
            _modify { _cow(); yield &_box.fields.islandExample }
        }
        public var exampleRecord: ExampleRecord? {
            get { _box.fields.exampleRecord }
            set { _cow(); _box.fields.exampleRecord = newValue }
            _modify { _cow(); yield &_box.fields.exampleRecord }
        }
        /// The record each island's walk was written from; a whiteboard redraw walks it (`TurnPlan.redrawOf`).
        public var walkedExamples: [SurfaceID: ExampleRecord] {
            get { _box.fields.walkedExamples }
            set { _cow(); _box.fields.walkedExamples = newValue }
            _modify { _cow(); yield &_box.fields.walkedExamples }
        }
        /// Record facts already said, so no layer says them again.
        public var exampleSpent: Set<String> {
            get { _box.fields.exampleSpent }
            set { _cow(); _box.fields.exampleSpent = newValue }
            _modify { _cow(); yield &_box.fields.exampleSpent }
        }
        /// The record's states (else the walk's narrations) plus the rule to say nothing specific beyond them.
        public var exampleFactsBlock: String? {
            if let exampleRecord { return exampleRecord.factsBlock }
            let steps = exampleSteps.enumerated().filter { !$0.element.isEmpty }
            guard !steps.isEmpty else { return nil }
            return (["The example on the whiteboard, as its walk shows it (\(steps.count) steps):"]
                + steps.map { "Step \($0.offset + 1): \($0.element)" }
                + ["When you speak about this example or about how anything works on it, take its values, its"
                    + " number of steps, passes, rounds or digits, and its results from these steps only. Do not state"
                    + " a value, a count or a result that is not in them; say it in general words instead."])
                .joined(separator: "\n")
        }
        /// The document the board's read pack teaches (`DocumentSourceStore`).
        public var documentInPlay: String? {
            get { _box.fields.documentInPlay }
            set { _cow(); _box.fields.documentInPlay = newValue }
            _modify { _cow(); yield &_box.fields.documentInPlay }
        }
        /// The held source (a read document, a pasted PR's diff), for answers from it.
        public var source: SourceRecord? {
            get { _box.fields.source }
            set { _cow(); _box.fields.source = newValue }
            _modify { _cow(); yield &_box.fields.source }
        }
        /// The pack whose first-pass picture the whiteboard owns; its deeper layers go on a companion island.
        public var packWalk: PackWalk? {
            get { _box.fields.packWalk }
            set { _cow(); _box.fields.packWalk = newValue }
            _modify { _cow(); yield &_box.fields.packWalk }
        }
        /// Every deep run claimed on the board (`subject` or `subject@revision`). A subject gets one deep run.
        public var deepRunSubjects: Set<String> {
            get { _box.fields.deepRunSubjects }
            set { _cow(); _box.fields.deepRunSubjects = newValue }
            _modify { _cow(); yield &_box.fields.deepRunSubjects }
        }
        /// Subjects whose walk lookup is still out; a turn about one sends no second lookup.
        public var walkLookupsWorking: Set<String> {
            get { _box.fields.walkLookupsWorking }
            set { _cow(); _box.fields.walkLookupsWorking = newValue }
            _modify { _cow(); yield &_box.fields.walkLookupsWorking }
        }
        /// `PresentationSkillRegistry.deepRunOpen`.
        public var deepRunsWorking: Set<String> {
            get { _box.fields.deepRunsWorking }
            set { _cow(); _box.fields.deepRunsWorking = newValue }
            _modify { _cow(); yield &_box.fields.deepRunsWorking }
        }
        /// `subject@revision` of an agent run's change whose report is held.
        public var changeReportSubject: String? {
            get { _box.fields.changeReportSubject }
            set { _cow(); _box.fields.changeReportSubject = newValue }
            _modify { _cow(); yield &_box.fields.changeReportSubject }
        }
        /// While set, Bicycle does not ask to draw again; it ends when Jev says the subject changed.
        public var drawDeclinedSubject: String? {
            get { _box.fields.drawDeclinedSubject }
            set { _cow(); _box.fields.drawDeclinedSubject = newValue }
            _modify { _cow(); yield &_box.fields.drawDeclinedSubject }
        }

        /// The skill island and the exchange record its walk was compiled from.
        public struct IslandExample: Sendable, Equatable, Codable {
            public var island: SurfaceID
            public var record: ExampleRecord
            public init(island: SurfaceID, record: ExampleRecord) {
                self.island = island
                self.record = record
            }
        }

        public struct PackWalk: Sendable, Equatable, Codable {
            public var skill: String
            public var subject: String
            /// The example the picture walks, for the pack's later layers.
            public var record: ExampleRecord?
            public var focus: Address?
            public init(skill: String, subject: String, record: ExampleRecord? = nil, focus: Address? = nil) {
                self.skill = skill
                self.subject = subject
                self.record = record
                self.focus = focus
            }
        }
        /// `render_mockup` draws the real screen only from a project's code. True when the app does not say (replay).
        public var hasProjectFolder: Bool {
            get { _box.fields.hasProjectFolder }
            set { _cow(); _box.fields.hasProjectFolder = newValue }
            _modify { _cow(); yield &_box.fields.hasProjectFolder }
        }
        public var codebaseInPlay: String? {
            get { _box.fields.codebaseInPlay }
            set { _cow(); _box.fields.codebaseInPlay = newValue }
            _modify { _cow(); yield &_box.fields.codebaseInPlay }
        }
        public var agentRun: AgentRunSession? {
            get { _box.fields.agentRun }
            set { _cow(); _box.fields.agentRun = newValue }
            _modify { _cow(); yield &_box.fields.agentRun }
        }
        /// The run record behind `agentRun`, read at the snapshot; it alone says whether the work is done.
        public var agentRunWork: WorkRun? {
            get { _box.fields.agentRunWork }
            set { _cow(); _box.fields.agentRunWork = newValue }
            _modify { _cow(); yield &_box.fields.agentRunWork }
        }
        public var brainstorm: BrainstormSession? {
            get { _box.fields.brainstorm }
            set { _cow(); _box.fields.brainstorm = newValue }
            _modify { _cow(); yield &_box.fields.brainstorm }
        }
        public var decision: DecisionSession? {
            get { _box.fields.decision }
            set { _cow(); _box.fields.decision = newValue }
            _modify { _cow(); yield &_box.fields.decision }
        }
        public var pendingOfferHeldAt: Date? {
            get { _box.fields.pendingOfferHeldAt }
            set { _cow(); _box.fields.pendingOfferHeldAt = newValue }
            _modify { _cow(); yield &_box.fields.pendingOfferHeldAt }
        }
        /// Prepared for the subject and not shown yet. Jev sees each beside the places; a pick places or plays it.
        public var ready: [ReadyItem] {
            get { _box.fields.ready }
            set { _cow(); _box.fields.ready = newValue }
            _modify { _cow(); yield &_box.fields.ready }
        }

        public struct ReadyItem: Sendable, Equatable, Codable {
            public enum Kind: String, Sendable, Equatable, Codable {
                /// The gist and the explanation island written ahead.
                case opening
                /// Kept from the paste (quick or full).
                case map
                /// On the board and not in view.
                case deepDive = "deep_dive"
            }
            public var kind: Kind
            /// From the skill's contract (`ready`).
            public var label: String
            public var surface: SurfaceID?
            public init(kind: Kind, label: String, surface: SurfaceID? = nil) {
                self.kind = kind
                self.label = label
                self.surface = surface
            }
            public var key: String { "ready-" + kind.rawValue.replacingOccurrences(of: "_", with: "-") }
        }

        public func readyItem(key: String) -> ReadyItem? {
            ready.first { $0.key == key }
        }
        /// `pr:<owner>/<repo>#<n>` or a local change's folder and branch. After the opening, turns about it are
        /// answered inside the skill; a walk replays only at `wants_walk`'s cut or on an offer.
        public var openingSubject: String? {
            get { _box.fields.openingSubject }
            set { _cow(); _box.fields.openingSubject = newValue }
            _modify { _cow(); yield &_box.fields.openingSubject }
        }
        public var openingRevision: String {
            get { _box.fields.openingRevision }
            set { _cow(); _box.fields.openingRevision = newValue }
            _modify { _cow(); yield &_box.fields.openingRevision }
        }
        public var openingDiff: String {
            get { _box.fields.openingDiff }
            set { _cow(); _box.fields.openingDiff = newValue }
            _modify { _cow(); yield &_box.fields.openingDiff }
        }
        public var openingGiven: Bool {
            get { _box.fields.openingGiven }
            set { _cow(); _box.fields.openingGiven = newValue }
            _modify { _cow(); yield &_box.fields.openingGiven }
        }
        /// The voice speaks the `spoken_gist` first on the explain turn.
        public var hasSpokenGist: Bool {
            get { _box.fields.hasSpokenGist }
            set { _cow(); _box.fields.hasSpokenGist = newValue }
            _modify { _cow(); yield &_box.fields.hasSpokenGist }
        }
        /// Spoken as written on the explain turn.
        public var spokenGist: String? {
            get { _box.fields.spokenGist }
            set { _cow(); _box.fields.spokenGist = newValue }
            _modify { _cow(); yield &_box.fields.spokenGist }
        }
        /// `user_experience` (who, before, after), for the voice to tell the user scene before any walk.
        public var userScene: String? {
            get { _box.fields.userScene }
            set { _cow(); _box.fields.userScene = newValue }
            _modify { _cow(); yield &_box.fields.userScene }
        }
        /// Laser mode `image`: an image turn is slow, so the voice holds first.
        public var laserSendsImage: Bool {
            get { _box.fields.laserSendsImage }
            set { _cow(); _box.fields.laserSendsImage = newValue }
            _modify { _cow(); yield &_box.fields.laserSendsImage }
        }
        public var planHasWalk: Bool {
            get { _box.fields.planHasWalk }
            set { _cow(); _box.fields.planHasWalk = newValue }
            _modify { _cow(); yield &_box.fields.planHasWalk }
        }
        /// Filled for that turn only; nil when the words name no file Canvas could find.
        public var codeLook: CodeLook? {
            get { _box.fields.codeLook }
            set { _cow(); _box.fields.codeLook = newValue }
            _modify { _cow(); yield &_box.fields.codeLook }
        }
        /// A work request with no task stated takes its subject from it first.
        public var notepad: String? {
            get { _box.fields.notepad }
            set { _cow(); _box.fields.notepad = newValue }
            _modify { _cow(); yield &_box.fields.notepad }
        }
        /// The utterance that opened the topic (`ConversationTopic`). Can be stale; taken only when a request refers back.
        public var topic: String? {
            get { _box.fields.topic }
            set { _cow(); _box.fields.topic = newValue }
            _modify { _cow(); yield &_box.fields.topic }
        }
        /// Each preview's recipe folder inside the run's project root.
        public var previewProjects: [SurfaceID: String] {
            get { _box.fields.previewProjects }
            set { _cow(); _box.fields.previewProjects = newValue }
            _modify { _cow(); yield &_box.fields.previewProjects }
        }
        public var servedIslands: [ServedIsland] {
            get { _box.fields.servedIslands }
            set { _cow(); _box.fields.servedIslands = newValue }
            _modify { _cow(); yield &_box.fields.servedIslands }
        }
        /// Filled for that turn only, when the words asked for code and `codeLook` resolved none.
        public var subjectCode: SubjectCode? {
            get { _box.fields.subjectCode }
            set { _cow(); _box.fields.subjectCode = newValue }
            _modify { _cow(); yield &_box.fields.subjectCode }
        }
        /// So "run this" means the drawing.
        public var whiteboardSelected: Bool {
            get { _box.fields.whiteboardSelected }
            set { _cow(); _box.fields.whiteboardSelected = newValue }
            _modify { _cow(); yield &_box.fields.whiteboardSelected }
        }
        public var workflowPending: Bool {
            get { _box.fields.workflowPending }
            set { _cow(); _box.fields.workflowPending = newValue }
            _modify { _cow(); yield &_box.fields.workflowPending }
        }
        public var workflowCompiling: Bool {
            get { _box.fields.workflowCompiling }
            set { _cow(); _box.fields.workflowCompiling = newValue }
            _modify { _cow(); yield &_box.fields.workflowCompiling }
        }
        /// The person's next turn answers it.
        public var workflowQuestion: String? {
            get { _box.fields.workflowQuestion }
            set { _cow(); _box.fields.workflowQuestion = newValue }
            _modify { _cow(); yield &_box.fields.workflowQuestion }
        }
        /// So "stop the workflow" stops it whatever its steps are doing.
        public var workflowRunning: Bool {
            get { _box.fields.workflowRunning }
            set { _cow(); _box.fields.workflowRunning = newValue }
            _modify { _cow(); yield &_box.fields.workflowRunning }
        }
        /// Global: every board sees the same list.
        public var savedWorkflowNames: [String] {
            get { _box.fields.savedWorkflowNames }
            set { _cow(); _box.fields.savedWorkflowNames = newValue }
            _modify { _cow(); yield &_box.fields.savedWorkflowNames }
        }

        public struct EditableSurface: Sendable, Equatable, Codable {
            public var surface: SurfaceID
            public var kindID: DocumentKind.ID
            public var title: String
            public var blocks: [JevAnswers.Option]      // EditableDocument.partOptions
            public var lastEdited: String?               // block id
            public var sendable: Bool                    // kind.send != nil
            public var sent: Bool
            public var changedSinceSent: Bool
            /// In document order.
            public var imageBlocks: [String]
            /// Its task's id once sent.
            public var request: UUID?
            public init(surface: SurfaceID, kindID: DocumentKind.ID, title: String, blocks: [JevAnswers.Option],
                        lastEdited: String?, sendable: Bool, sent: Bool, changedSinceSent: Bool = false,
                        imageBlocks: [String] = [], request: UUID? = nil) {
                self.request = request
                self.imageBlocks = imageBlocks
                self.surface = surface
                self.kindID = kindID
                self.title = title
                self.blocks = blocks
                self.lastEdited = lastEdited
                self.sendable = sendable
                self.sent = sent
                self.changedSinceSent = changedSinceSent
            }
        }
        public var editables: [EditableSurface] {
            get { _box.fields.editables }
            set { _cow(); _box.fields.editables = newValue }
            _modify { _cow(); yield &_box.fields.editables }
        }
        public var writingFocus: SurfaceID? {
            get { _box.fields.writingFocus }
            set { _cow(); _box.fields.writingFocus = newValue }
            _modify { _cow(); yield &_box.fields.writingFocus }
        }
        public var highlight: Address? {
            get { _box.fields.highlight }
            set { _cow(); _box.fields.highlight = newValue }
            _modify { _cow(); yield &_box.fields.highlight }
        }
        public var highlightText: String? {
            get { _box.fields.highlightText }
            set { _cow(); _box.fields.highlightText = newValue }
            _modify { _cow(); yield &_box.fields.highlightText }
        }
        /// The component a voice edit is read against: focus, else the caret's, else the only one on screen.
        public var editTarget: EditableSurface? {
            editables.first { $0.surface == writingFocus }
                ?? caret.flatMap { c in editables.first { $0.surface == c.surface } }
                ?? (editables.count == 1 ? editables[0] : nil)
        }

        public init(islandInView: SurfaceID? = nil, subjectIsland: SurfaceID? = nil,
                    subjectBlocks: [Address] = [], places: [Place] = [], openTasks: [OpenTask] = [],
                    walks: WalkStacks = WalkStacks(), caret: Address? = nil,
                    pendingOffer: PendingOffer? = nil, finishedAnswer: Address? = nil) {
            _box = _Box(_Fields(subjectBlocks: subjectBlocks, places: places, openTasks: openTasks, walks: walks))
            self.islandInView = islandInView
            self.subjectIsland = subjectIsland
            self.subjectBlocks = subjectBlocks
            self.places = places
            self.openTasks = openTasks
            self.walks = walks
            self.caret = caret
            self.pendingOffer = pendingOffer
            self.finishedAnswer = finishedAnswer
        }

        public static let empty = BoardState()

        public func lastShownWalk(for person: Patch.Actor) -> Walk? {
            walks.lastShown(for: person)
        }

    }
}

extension Decide {
    /// Where a turn about the skill island goes on that island.
    public struct SkillSection: Sendable, Equatable {
        public var island: SurfaceID
        /// e.g. `#why`; `nil` shows the island.
        public var anchor: String?
        /// The voice says each frame's caption as it lights (`LoopNarrator`).
        public var walksLoop: Bool
        /// Shown while the voice tells the user scene, before the walk moves to `anchor`. `nil` walks at once.
        public var scene: String?
        /// The subject's opening (gist, scene, walk); once per subject.
        public var opening: Bool
        /// `control_kind` continue: only then does a question-paused walk go on from its frame.
        public var continues: Bool = false
        /// `control_kind` start_over or "again"; otherwise a question-paused walk goes on from its frame.
        public var startsOver: Bool = false

        public init(island: SurfaceID, anchor: String?, walksLoop: Bool = false, scene: String? = nil,
                    opening: Bool = false) {
            self.island = island
            self.anchor = anchor
            self.walksLoop = walksLoop
            self.scene = scene
            self.opening = opening
        }

        public var traceName: String {
            island + (scene.map { "#" + $0 + ">" } ?? "") + (anchor.map { "#" + $0 } ?? "") + (walksLoop ? ":walk" : "")
                + (opening ? ":opening" : "")
        }
    }
}

extension Decide.BoardState {
    /// Registered when its job starts, drawn or still being written. A turn about the same subject continues it.
    public struct SkillIsland: Sendable, Equatable, Codable {
        public var surface: SurfaceID
        /// e.g. `code-change`.
        public var skill: String
        /// The PR's short name, when the skill is about one.
        public var subject: String?
        public var preview: SurfaceID?
        /// Every section anchor of the recipe, in order.
        public var anchors: [String]
        public var drawn: [String]
        /// A job still writes into the island: it cannot be amended now.
        public var writing: Bool
        /// Of `#before-after`, once drawn.
        public var loop: String?
        /// `background.walk`, one caption per frame.
        public var walkCaptions: [String]
        /// Of `#changes`, in order.
        public var changeSteps: [String]
        /// Statement (Part included) to section anchor, so a part `which_part` names maps to its section.
        public var sectionOf: [String: String]
        /// Statements and anchors holding a `Loop`; a plan that shows one walks its Loops.
        public var walkBlocks: Set<String>
        /// Sections by role from the contract (walk, user scene, steps, map data). `nil` when absent.
        public var walkAnchor: String?
        public var sceneAnchor: String?
        public var stepsAnchor: String?
        public var mapAnchor: String?
        /// A deep run of this subject still works.
        public var deepRunOpen: Bool = false
        /// So a follow-up is queued for this island's run only.
        public var deepRun: Decide.TurnPlan.QueuedForRun?
        /// Answers from the source, in order.
        public var askSections: [String] = []
        /// In document order, each with a short line of what it says.
        public var sections: [Section] = []
        /// Job item titles, each sent to a background agent when clicked or said.
        public var jobs: [String] = []

        public struct Section: Sendable, Equatable, Codable {
            public var anchor: String
            public var line: String
            public init(anchor: String, line: String) {
                self.anchor = anchor
                self.line = line
            }
        }

        public init(surface: SurfaceID, skill: String, subject: String? = nil, preview: SurfaceID? = nil,
                    anchors: [String] = [], drawn: [String] = [], writing: Bool = false, loop: String? = nil,
                    walkCaptions: [String] = [], changeSteps: [String] = [], sectionOf: [String: String] = [:],
                    walkBlocks: Set<String> = [], walkAnchor: String? = nil, sceneAnchor: String? = nil,
                    stepsAnchor: String? = nil, mapAnchor: String? = nil) {
            self.walkAnchor = walkAnchor
            self.sceneAnchor = sceneAnchor
            self.stepsAnchor = stepsAnchor
            self.mapAnchor = mapAnchor
            self.sectionOf = sectionOf
            self.walkBlocks = walkBlocks
            self.surface = surface
            self.skill = skill
            self.subject = subject
            self.preview = preview
            self.anchors = anchors
            self.drawn = drawn
            self.writing = writing
            self.loop = loop
            self.walkCaptions = walkCaptions
            self.changeSteps = changeSteps
        }

        /// As Jev's `target` and `thing_on_board` list it.
        public static func sectionKey(_ surface: SurfaceID, anchor: String) -> String {
            surface + "#section:" + anchor
        }
    }
}

extension Decide.BoardState {
    /// `PullRequestRef` only finds it; whether a map is shown is Jev's call.
    public struct PullRequestInPlay: Sendable, Equatable, Codable {
        public enum Source: String, Sendable, Equatable, Codable {
            case turn
            case paste
            /// Earlier in the conversation.
            case conversation
            /// "PR 136", repo from an earlier link or the folder's remote.
            case number
            /// The pull request the board's own agent run pushed to.
            case run
        }

        public var ref: PullRequestRef
        public var source: Source
        /// When the host reported it in time.
        public var size: PullRequestSize?
        public var mapOnBoard: SurfaceID?
        /// A map asked for at `quick` is placed at once and filled in when the file links are ready.
        public var mapStage: PullRequestMaterialStore.MapStage = .none

        public init(ref: PullRequestRef, source: Source, size: PullRequestSize? = nil, mapOnBoard: SurfaceID? = nil) {
            self.ref = ref
            self.source = source
            self.size = size
            self.mapOnBoard = mapOnBoard
        }

        public var described: String {
            "pull request \(ref.shortName) (\(size?.described ?? "size unknown"))"
        }

        /// Canvas wrote these words itself, so matching them is not reading the person's words.
        public static let walkClickText = "Walk me through this pull request"
    }
}

public protocol BoardStateProvider: Sendable {
    func boardState() async -> Decide.BoardState
    /// Nil when nothing resolves.
    func codeLook(for text: String) async -> Decide.CodeLook?
    /// An entry file per preview project, plus retrieval hits that are project files. Nil with no folder.
    func subjectCode(previewFolders: [SurfaceID: String], retrieved: [String]) async -> Decide.SubjectCode?
    /// When the tour takes the turn; nil elsewhere.
    func guideLine(for words: String, source: Decide.TurnSource) async -> String?
    func guideTourActive() async -> Bool
    func guideTourHoldsSideEffects() async -> Bool
    func guideQuestion() async -> Decide.GuideQuestion?
    /// A background agent's open question on this board, held as an offer so a reply can answer it.
    func agentQuestion() async -> Decide.Offer?
    /// From `words`, else a paste, else the newest in `history`. The size is fetched once per PR, waited for at most `waitingAtMost`.
    func pullRequest(words: String, history: [String], waitingAtMost: Duration) async
        -> Decide.BoardState.PullRequestInPlay?
}

extension BoardStateProvider {
    public func codeLook(for text: String) async -> Decide.CodeLook? { nil }
    public func subjectCode(previewFolders: [SurfaceID: String], retrieved: [String]) async -> Decide.SubjectCode? {
        nil
    }
    public func guideLine(for words: String, source: Decide.TurnSource) async -> String? { nil }
    public func guideTourActive() async -> Bool { false }
    public func guideTourHoldsSideEffects() async -> Bool { false }
    public func guideQuestion() async -> Decide.GuideQuestion? { nil }
    public func agentQuestion() async -> Decide.Offer? { nil }
    public func pullRequest(words: String, history: [String], waitingAtMost: Duration) async
        -> Decide.BoardState.PullRequestInPlay? { nil }
}

extension Patch.Actor {
    /// One person per Mac, so anyone speaking or typing on it is this actor.
    public static var localPerson: Patch.Actor { .person("person") }
}

// MARK: - Trace names

extension Address {
    public var traceName: String { optionKey }
}

extension Patch.Actor {
    public var traceName: String {
        switch self {
        case let .person(name): "person:" + name
        case let .agent(name): "agent:" + name
        }
    }
}

extension Decide.Intent {
    public var traceName: String {
        switch self {
        case .answer: "answer"
        case .noise: "noise"
        case let .work(ref): "work:" + ref.traceName
        case let .control(control, root): "control:" + control.traceName + (root.map { ":" + $0.traceName } ?? "")
        case let .offerReply(reply): "offer:" + reply.rawValue
        case let .edit(address, mode): "edit:" + mode.rawValue + ":" + address.traceName
        case let .show(address): "show:" + address.traceName
        case let .present(address): "present:" + address.traceName
        case .restorePresentation: "restore_presentation"
        case let .serve(control, address): "serve:" + control.rawValue + ":" + address.traceName
        case let .undo(address): "undo:" + address.traceName
        case let .endFocus(surface): "end_focus:" + surface
        case let .createDocument(kind): "create_document:" + kind
        case let .focusDocument(surface): "focus_document:" + surface
        case let .sendDocument(surface): "send_document:" + surface
        case let .showBrief(words): "show_brief:" + words
        case let .splitBrief(address): "split_brief:" + address.traceName
        case let .workflow(turn): "workflow:" + turn.traceName
        case .openBrowser: "open_browser"
        }
    }
}

extension Decide.TaskRef {
    public var traceName: String { (task.map { $0.uuidString.lowercased() } ?? "new") + ":" + action.rawValue }
}

extension Decide.WalkControl {
    public var traceName: String {
        switch self {
        case .next: "next"
        case .back: "back"
        case let .goto(index): "goto:\(index)"
        case .resume: "resume"
        case .pause: "pause"
        case .stop: "stop"
        }
    }
}

extension Decide.Action {
    public var traceName: String {
        switch self {
        case let .show(address): "show:" + address.traceName
        case let .present(address): "present:" + address.traceName
        case .restorePresentation: "restore_presentation"
        case let .serve(control, address): "serve:" + control.rawValue + ":" + address.traceName
        case let .move(address): "move:" + address.traceName
        case let .draw(address): "draw:" + address.traceName
        case let .openIsland(address): "open_island:" + address.traceName
        case let .amend(address): "amend:" + address.traceName
        case let .dispatch(ref): "dispatch:" + ref.traceName
        case let .send(ref): "send:" + ref.traceName
        case let .reroute(ref): "reroute:" + (ref.task.map { $0.uuidString.lowercased() } ?? "recent")
        case .stopSpeaking: "stop_speaking"
        case .say: "say"
        case let .changeMap(.build(pr, walk)): "change_map:build:" + pr.shortName + (walk ? ":walk" : "")
        case let .changeMap(.walk(surface)): "change_map:walk:" + surface
        case let .changeMap(.openFile(card)): "change_map:open_file:" + card.traceName
        case let .openBrowserTab(site): "open_browser_tab" + (site.isEmpty ? "" : ":" + site)
        case let .guide(.accept(kind)): "guide:accept:" + kind.rawValue
        case let .guide(.decline(kind)): "guide:decline:" + kind.rawValue
        case let .guide(.pick(key)): "guide:pick:" + key
        case let .answerAgent(questionID, _, _): "answer_agent:" + questionID
        }
    }
}

extension Decide.OfferKind {
    public var traceName: String {
        switch self {
        case .sendAgent: "send_agent"
        case .askTask: "ask_task"
        case let .continueWalk(root, step): "continue_walk:" + root.traceName + (step.map { ":\($0)" } ?? "")
        case let .consent(task): "consent:" + task.uuidString.lowercased()
        case .route: "route"
        case let .look(address): "look:" + address.traceName
        case let .restartWalk(root): "restart_walk:" + root.traceName
        case .meaning: "meaning"
        case let .choosePart(surface, _, _, _): "choose_part:" + surface
        case let .drawOnWhiteboard(_, together): together ? "draw_together" : "draw_on_whiteboard"
        case .lookUpInProject: "look_up_in_project"
        case let .walkOrFresh(root, _): "walk_or_fresh:" + root.traceName
        case let .addToTaskOrNew(task, _): "add_to_task_or_new:" + task.uuidString.lowercased()
        case let .walkFlowchart(root): "walk_flowchart:" + root.traceName
        case let .changeMap(pr): "change_map:" + pr.shortName
        case let .diveIntoPullRequest(pr): "dive_into_pull_request:" + pr.shortName
        case let .waysDeeper(island, options, _): "ways_deeper:" + island + ":" + options.map(\.key).joined(separator: ",")
        case let .stopTask(task): "stop_task" + (task.map { ":" + $0.uuidString.lowercased() } ?? "")
        case .openInBrowser: "open_in_browser"
        case let .operateOnWebsite(_, tab): "operate_on_website" + (tab.map { ":" + $0 } ?? "")
        case let .guide(question): "guide:" + question.kind.rawValue
        case .brainstormOrOneShot: "brainstorm_or_one_shot"
        case .decideFork: "decide_fork"
        case let .chooseAction(first, second, _): "choose_action:" + first + "/" + second
        case let .chooseIsland(first, second, _, _): "choose_island:" + first + "/" + second
        case .drawOnBoard: "draw_on_board"
        case let .sendLoopBrief(pack, _): "send_loop_brief:" + pack
        case let .dropLoopForWork(pack, _): "drop_loop_for_work:" + pack
        case let .agentQuestion(offer): "agent_question:" + offer.questionID
        }
    }
}

extension Decide.DrawingMode {
    public var traceName: String {
        switch self {
        case .new: "new"
        case let .edit(address): "edit:" + address.traceName
        case let .walk(address): "walk:" + address.traceName
        }
    }
}

extension Decide.Placement {
    public var traceName: String {
        switch self {
        case .newIsland: "new_island"
        case let .amend(address): "amend:" + address.traceName
        case .none: "none"
        }
    }
}

extension Decide.VoiceBudget {
    public var traceName: String {
        switch self {
        case .full: "full"
        case .gistAndNudge: "gist_and_nudge"
        case .oneAcknowledgingLine: "one_line"
        case .short: "short"
        case .walk: "walk"
        case .guessMeaning: "guess_meaning"
        case .askToRepeat: "ask_to_repeat"
        case .askWhichMeant: "ask_which_meant"
        case .answerAndCheck: "answer_and_check"
        case .none: "none"
        }
    }
}

extension Decide.PlanSource {
    public var traceName: String {
        switch self {
        case .pause: "pause"
        case .final: "final"
        case .app: "app"
        case .recall: "recall"
        case .event: "event"
        }
    }
}

extension Decide.BoardState {
    /// The frame a walk is paused on (or just ended on), with the cue table of its parts.
    public struct PausedWalk: Sendable, Equatable, Codable {
        /// A "why" is answered from the example, never a made-up general reason.
        public static let whyRule = "A \"why\" or \"how come\" question: give the reason the example on screen shows. "
            + "When the facts above give the example's reason, give that reason in your own words; do not invent "
            + "another. Point at the items the reason is about with their markers, not at other items. Name a step "
            + "only by the title shown on screen, never by a step number. Say what would go wrong without it: when "
            + "the facts say what the places would hold without the property, say that result with its items. When "
            + "the reason shows only in a later step, say so and name that step by its title. Never give a general "
            + "reason that the example's steps do not show. Show the contrast: when the facts give the other way, say "
            + "what the other way gives, with its items, while it is drawn. Define every term from the record's terms "
            + "the first time you use it; use no other technical term. A fact marked already said is not said again."

        public enum Surface: String, Sendable, Equatable, Codable {
            case island
            case whiteboard
        }

        public var surface: Surface
        /// The Loop's island, or the whiteboard.
        public var island: SurfaceID
        /// `nil` on the whiteboard.
        public var statement: String?
        /// `nil` for a Loop.
        public var root: Address?
        /// 0-based.
        public var frame: Int
        public var frameCount: Int
        /// Nothing resumes after the answer.
        public var ended: Bool
        /// Goes on by itself after the answer.
        public var resumes: Bool
        public var cues: CueTable
        /// In words for the voice prompt.
        public var promptBlock: String
        /// 1-based beat of the paused step; nil when the whole step was heard or unknown.
        public var beat: Int?
        /// The what-if drawn as a ghost during the answer (`naive` for the naive state); removed on resume.
        public var contrast: String?
        public var contrastDraw: [DrawOperation] = []
        public var contrastUndo: [DrawOperation] = []
        /// Marked spent at plan time.
        public var gives: [String] = []
        /// For the facts-spent ledger.
        public var recordKey: String?

        public init(surface: Surface, island: SurfaceID, statement: String? = nil, root: Address? = nil,
                    frame: Int, frameCount: Int, ended: Bool, resumes: Bool, cues: CueTable,
                    promptBlock: String) {
            self.surface = surface
            self.island = island
            self.statement = statement
            self.root = root
            self.frame = frame
            self.frameCount = frameCount
            self.ended = ended
            self.resumes = resumes
            self.cues = cues
            self.promptBlock = promptBlock
        }

        /// `island:L1#lp:3/6`, `:ended` when the walk ended.
        public var traceName: String {
            "\(surface.rawValue):\(island)" + (statement.map { "#" + $0 } ?? "") + ":\(frame + 1)/\(frameCount)"
                + (ended ? ":ended" : "")
        }
    }
}

extension Decide.TurnPlan: CustomReflectable {}

extension Decide.BoardState: CustomReflectable {}

// `CanvasMac replay-decide` writes `Decide.plan`'s inputs to the trace and reads them back unchanged.
extension Decide.BoardState._Fields: Codable {}
extension Decide.BoardState: Codable {
    public init(from decoder: Decoder) throws { _box = _Box(try _Fields(from: decoder)) }
    public func encode(to encoder: Encoder) throws { try _box.fields.encode(to: encoder) }
}
extension Decide.Turn: Codable {}
extension Decide.Thresholds: Codable {}

extension Decide.TurnPlan {
    /// The island's own skill run, with the subject and revision it reads, so a question queued for one PR
    /// revision never reaches a run of another.
    public struct QueuedForRun: Sendable, Equatable, Codable {
        public var run: UUID
        public var subject: String
        public var revision: String

        public init(run: UUID, subject: String, revision: String) {
            self.run = run
            self.subject = subject
            self.revision = revision
        }
    }
}
