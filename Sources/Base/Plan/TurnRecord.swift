import Foundation

/// The turn as a platform object: one record per turn id, written by Decide before anything runs.
/// Parts read it by turn id and only append outcomes; `TurnRecords` owns it.
public struct TurnRecord: Codable, Sendable, Equatable {
    /// Bumped when a section changes meaning; older rows still decode.
    public static let currentSchema = 1

    public var schema = TurnRecord.currentSchema
    public let op: UUID
    public var boardID: UUID?
    public var at: Date
    /// The plan version this record was built from; a higher one replaces it.
    public var planVersion: Int
    public var words: Words
    /// What the channels captured with the words (pastes, laser marks); nil on rows saved before.
    public var attachments: [TurnAttachment]?
    /// What the person does; only `.act` starts a skill step. Nil: unanswered.
    public var act: JevAnswers.PersonAct?
    public var answerer: Answerer
    public var island: Island
    public var run: Run
    public var camera: Camera
    public var waitsOn: WaitsOn
    /// Append-only, through `TurnRecords.append`.
    public var outcomes: [Outcome] = []
    /// How the person was told the turn's background result; nil until one lands. Written by `TurnRecords.delivered`.
    public var delivery: Delivery?

    public struct Words: Codable, Sendable, Equatable {
        public var text: String
        /// The unused turn's words these joined.
        public var joinedFrom: String?
        /// Words an earlier conversation heard and never answered, asked again by this turn (`TurnWords.carried`).
        public var carriedFrom: String?
    }

    public enum Who: String, Codable, Sendable, Equatable {
        case voice, islandWriter, agent, skillLoop, none
    }

    public struct Answerer: Codable, Sendable, Equatable {
        public var who: Who
        public var spokenLineOwner: Who?
        public var voiceBudget: String
    }

    public enum Placement: Codable, Sendable, Equatable {
        case new(reserved: [String])
        case amend(Address)
        case none
    }

    public struct Island: Codable, Sendable, Equatable {
        public var placement: Placement
        public var sections: [String]?
        public var rewritesOnlySections: Bool?
        public var twoWaySubject: String?
        /// The skill run whose result fills the island.
        public var runFillsIsland: UUID?
    }

    public enum Session: String, Codable, Sendable, Equatable {
        case resume, fork, fresh
    }

    public struct Run: Codable, Sendable, Equatable {
        public var action: JevAnswers.TaskAction?
        /// The open task a confirm, refine or reroute is for (`TaskRef.task`). `nil`: none named.
        public var taskID: UUID?
        /// Jev's `which_task` route; `BoardTask.noTaskID` when it routed to no task.
        public var boardTaskID: UUID?
        public var session: Session?
        /// Filled as runs bind to the turn.
        public var runIDs: [UUID] = []
        /// The task this turn's request opened, written once it goes out (`TurnRecords.opened`).
        public var openedTask: UUID?
        /// The island the turn came from: a click, a selection, or the island it amends.
        public var originIsland: Address?
        /// True when a plan of this turn asked for work, sent or not. Optional so older rows decode.
        public var asksWork: Bool?
        /// Where a reroute moves its task (`TaskRef.route`); nil when no route word was heard.
        public var route: BackgroundRoutePreference?
    }

    public enum CameraWhen: String, Codable, Sendable, Equatable {
        case now, firstContent, never
    }

    public struct Camera: Codable, Sendable, Equatable {
        public var moveTo: Address?
        public var when: CameraWhen?
        /// The view stays; the voice says this line, naming where the result is.
        public var tellToLook: String?

        public init(moveTo: Address? = nil, when: CameraWhen? = nil, tellToLook: String? = nil) {
            self.moveTo = moveTo
            self.when = when
            self.tellToLook = tellToLook
        }
    }

    /// What the turn waits on from the person: the asks it held, each open until answered. Written only by `TurnRecords`.
    public struct WaitsOn: Codable, Sendable, Equatable {
        /// Oldest first; an answered ask stays as the record of its answer.
        public var asks: [Held] = []

        public struct Held: Codable, Sendable, Equatable {
            public var ask: OpenAsk
            /// What Decide runs when the ask is answered.
            public let offer: Decide.Offer
        }

        public init() {}

        /// Rows saved before asks carry none.
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            asks = try container.decodeIfPresent([Held].self, forKey: .asks) ?? []
        }

        /// The turn's newest open ask.
        public var newest: Held? { asks.last { $0.ask.isOpen } }
        public var offer: Decide.Offer? { newest?.offer }
        public var openQuestionID: String? {
            if case let .agentQuestion(question)? = offer?.kind { question.questionID } else { nil }
        }
        public var isOpen: Bool { newest != nil }
    }

    /// A finished background result is always told; this says how, and when.
    public struct Delivery: Codable, Sendable, Equatable {
        public enum How: String, Codable, Sendable, Equatable {
            /// Not told yet.
            case notYet
            case voice
            case tone
            case banner
            case boardCard
            /// The person showed or closed it on the board.
            case opened
        }

        public var how: How
        public var at: Date
        public var runID: UUID?
        /// The result's spoken line, said at the next call while it is still waiting.
        public var line: String?

        public init(how: How, at: Date = Date(), runID: UUID? = nil, line: String? = nil) {
            self.how = how
            self.at = at
            self.runID = runID
            self.line = line
        }

        /// Heard or opened. Anything less is said once when the next call starts.
        public var isDone: Bool { how == .voice || how == .opened }
    }

    /// A part's result. `runID` binds a background run to the turn.
    public struct Outcome: Codable, Sendable, Equatable {
        public var part: String
        public var state: String
        public var reason: String?
        public var runID: UUID?
        public var at: Date

        public init(part: String, state: String, reason: String? = nil, runID: UUID? = nil, at: Date = Date()) {
            self.part = part
            self.state = state
            self.reason = reason
            self.runID = runID
            self.at = at
        }

        /// The skills whose steps report here: their state for the voice comes only from these outcomes.
        public static let skillParts: Set<String> = ["brainstorm", "agent-run", "decision"]

        public var isSkillStep: Bool { Self.skillParts.contains(part) }

        /// The voice says what the turn's actions did from this block only.
        public static func voiceBlock(_ outcomes: [Outcome]) -> String {
            "What this turn did (the only source for what was sent, picked or is still open):\n"
                + outcomes.map { "- \($0.part): \($0.state)" + ($0.reason.map { ": " + $0 } ?? "") }.joined(separator: "\n")
        }
    }
}

extension TurnRecord {
    /// The one place a plan becomes a record.
    public init(plan: Decide.TurnPlan, turn: Decide.Turn, joinedFrom: String? = nil, carriedFrom: String? = nil,
                attachments: [TurnAttachment] = []) {
        op = turn.id
        at = turn.at
        planVersion = plan.version
        words = Words(text: turn.text, joinedFrom: joinedFrom, carriedFrom: carriedFrom)
        self.attachments = attachments
        act = plan.act

        var work: Decide.TaskRef?
        var reroute: Decide.TaskRef?
        for action in plan.actions {
            switch action {
            case let .dispatch(ref), let .send(ref):
                if work == nil { work = ref }
            case let .reroute(ref):
                if reroute == nil { reroute = ref }
            default:
                break
            }
        }
        let skillLoop = plan.loopSpeaks || plan.agentRun != nil || plan.brainstorm != nil || plan.decision != nil
        let who: Who
        if plan.writerAnswers { who = .islandWriter }
        else if work != nil || reroute != nil { who = .agent }
        else if skillLoop { who = .skillLoop }
        else if plan.intent == .noise || (plan.voiceBudget == .none && plan.pieces.isEmpty) { who = Who.none }
        else { who = .voice }
        let speaks = plan.voiceBudget != .none
        let lineOwner: Who? = speaks ? (plan.writerAnswers ? Who.islandWriter : Who.voice) : nil
        answerer = Answerer(who: who, spokenLineOwner: lineOwner, voiceBudget: plan.voiceBudget.traceName)

        let placement: Placement = switch plan.placement {
        case .newIsland: .new(reserved: plan.mintedIslands)
        case let .amend(address): .amend(address)
        case .none: plan.mintedIslands.isEmpty ? Placement.none : .new(reserved: plan.mintedIslands)
        }
        // An answer added to a two-way quick island rewrites only its answer and checking sections.
        var rewritesOnly: Bool?
        if plan.twoWaySubject != nil, case let .amend(address) = plan.placement {
            rewritesOnly = GeneralPlanStore.shared.plan(island: address.surface)?.mode == .island
        }
        island = Island(placement: placement, sections: plan.authorSections, rewritesOnlySections: rewritesOnly,
                        twoWaySubject: plan.twoWaySubject, runFillsIsland: plan.queuedForRun?.run)

        var amended: Address?
        if case let .amend(address) = plan.placement { amended = address }
        var asksWork = false
        if case .work = plan.intent { asksWork = true }
        switch plan.offer?.kind {
        case .sendAgent?, .askTask?: asksWork = true
        default: break
        }
        let task = work ?? reroute
        run = Run(action: task?.action, taskID: task?.task,
                  boardTaskID: plan.boardTask.map { $0.taskID ?? BoardTask.noTaskID }, session: nil,
                  originIsland: turn.anchors.first ?? turn.origin.map { Address(surface: $0) } ?? amended,
                  asksWork: asksWork ? true : nil, route: task?.route)

        camera = plan.camera

        // The wait opens when the reply asks the plan's offer (`TurnRecords.holdOffer`).
        waitsOn = WaitsOn()
    }

    /// The person's words when the turn asked for work and sent none; the next turn may send them.
    public var unsentRequest: String? {
        guard run.asksWork == true, run.action == nil || run.action == .reroute, !words.text.isEmpty else { return nil }
        return words.text
    }

    /// "Answer now, go deeper": the turn's run fills the new quick island the turn opened.
    public var runFillsQuickIsland: Bool {
        guard island.twoWaySubject != nil, case .new = island.placement else { return false }
        return true
    }

    /// Whether the view moves to `surface` (nil: the drawing) when it first shows. A turn
    /// moves it only where its camera points; work no turn decided (a replay, a run's result) moves it.
    public static func movesView(_ record: TurnRecord?, to surface: SurfaceID?) -> Bool {
        guard let camera = record?.camera, let when = camera.when else { return true }
        guard when != .never else { return false }
        guard let surface, let target = camera.moveTo?.surface else { return true }
        return target == surface
    }

    /// Where the open question belongs on the board.
    public var waitAddress: Address? { place(of: waitsOn.offer) }

    /// The offer's own place, else where the turn moved the view or the island it amended. `nil` when none.
    public func place(of offer: Decide.Offer?) -> Address? {
        switch offer?.kind {
        case let .look(address)?, let .continueWalk(address, _)?, let .restartWalk(address)?,
             let .walkOrFresh(address, _)?, let .walkFlowchart(address)?:
            return address
        case let .choosePart(surface, _, _, _)?, let .waysDeeper(surface, _, _)?, let .chooseIsland(surface, _, _, _)?:
            return Address(surface: surface)
        default:
            if let moveTo = camera.moveTo { return moveTo }
            if case let .amend(address) = island.placement { return address }
            return nil
        }
    }

    /// The island writer answers: it gets no voice words, and its landing line is the turn's spoken line.
    /// Otherwise the voice answered and an island this turn wrote lands silent.
    public var writerAnswers: Bool { answerer.spokenLineOwner == .islandWriter }

    public var traceLine: String {
        let placement: String = switch island.placement {
        case let .new(reserved): "new:" + (reserved.isEmpty ? "-" : reserved.joined(separator: ","))
        case let .amend(address): "amend:" + address.traceName
        case .none: "none"
        }
        let task = run.taskID.map { ":" + String($0.uuidString.lowercased().prefix(8)) } ?? ""
        let runPart = run.action.map { $0.rawValue + task } ?? "none"
        let waits = [waitsOn.offer.map { "offer:" + $0.kind.traceName },
                     waitsOn.openQuestionID.map { "question:" + $0 }].compactMap { $0 }
        return "turn record op=\(op.uuidString.lowercased().prefix(8)) version=\(planVersion)"
            + " act=\(act?.rawValue ?? "unanswered") answerer=\(answerer.who.rawValue) island=\(placement) run=\(runPart)"
            + " camera=\(camera.when?.rawValue ?? "none")\(camera.moveTo.map { ":" + $0.traceName } ?? "")"
            + " waits_on=\(waits.isEmpty ? "none" : waits.joined(separator: ","))"
    }
}

extension Decide.TurnPlan {
    /// Where the view goes this turn, and when. Decided here once, from where the
    /// result lands, never from the action kind; executors read it from the turn record.
    public var camera: TurnRecord.Camera {
        for action in actions {
            switch action {
            case let .show(address), let .present(address), let .move(address):
                return TurnRecord.Camera(moveTo: address, when: .now)
            default:
                continue
            }
        }
        guard let lands = resultLands else { return TurnRecord.Camera(when: .never) }
        if holdsView {
            return TurnRecord.Camera(when: .never, tellToLook: lands.what + " opens on the board; say \"show\" to go there.")
        }
        return TurnRecord.Camera(moveTo: lands.place, when: .firstContent)
    }

    /// Where the turn's result lands: the island it amends or opens, its drawing, the island its run or skill card
    /// opens. `nil`: nowhere (a spoken answer, a control). `place` is nil when the surface is not minted yet.
    public var resultLands: (place: Address?, what: String)? {
        if case let .amend(address) = placement { return (address, "The change") }
        let writesIsland = placement == .newIsland || pieces.contains { if case .island = $0.content { true } else { false } }
        if writesIsland || !mintedIslands.isEmpty {
            return (mintedIslands.first.map { Address(surface: $0) }, "The answer")
        }
        if pieces.contains(where: { if case .whiteboard = $0.content { true } else { false } }) { return (nil, "The drawing") }
        let startsRun = actions.contains {
            switch $0 {
            case .dispatch, .reroute: true
            case let .send(ref): ref.action == .confirm
            default: false
            }
        }
        if startsRun { return (nil, "The agent's work") }
        let opensCard = [agentRunFirst, agentRun].contains { Self.opensCard($0) }
            || [brainstormFirst, brainstorm].contains { Self.opensCard($0) } || Self.opensCard(decision)
        return opensCard ? (nil, "The new card") : nil
    }

    /// Steps that mint a skill card: an open, a replace, or a hand-off to an agent run.
    static func opensCard(_ step: Decide.AgentRunStep?) -> Bool {
        switch step {
        case .open?, .replace?: true
        default: false
        }
    }

    static func opensCard(_ step: Decide.BrainstormStep?) -> Bool {
        switch step {
        case .open?, .replace?, .send?: true
        case let .approve(_, build)?: build
        default: false
        }
    }

    static func opensCard(_ step: Decide.DecisionStep?) -> Bool {
        switch step {
        case .open?, .handOff?: true
        default: false
        }
    }

    /// Islands this plan reserves or opens, first first, once each.
    public var mintedIslands: [String] {
        var ids: [String] = []
        for piece in pieces {
            guard case .island = piece.content, let surface = piece.reserved?.surface,
                  !ids.contains(surface) else { continue }
            ids.append(surface)
        }
        for action in actions {
            guard case let .openIsland(address) = action, !ids.contains(address.surface) else { continue }
            ids.append(address.surface)
        }
        return ids
    }
}
