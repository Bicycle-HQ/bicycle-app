import Foundation
import Base
import RuntimeCore
import KnowledgeBase

// Values passed between `DecideProcessor` and `ReplyProcessor`; the two actors share no state by reference.

/// Counts as asked only if the person heard it (`playback`).
public struct HeldOffer: Sendable {
    public let offer: Decide.Offer
    public let turn: UUID
    public let heldAt: Date
    public var playback: OfferPlayback
    /// Where the line sits in the reply, for reading the speaker's playback records; `nil` when no reply text carried it.
    public var span: OfferSpan?
    /// The island it points at takes its real address from here once shown.
    public var visual: PendingVisual?
    /// A barge-in counted after this cuts the offer's line; one counted before does not.
    public var epoch = 0

    public init(offer: Decide.Offer, turn: UUID, heldAt: Date, playback: OfferPlayback,
                 span: OfferSpan? = nil, visual: PendingVisual? = nil, epoch: Int = 0) {
        self.offer = offer
        self.turn = turn
        self.heldAt = heldAt
        self.playback = playback
        self.span = span
        self.visual = visual
        self.epoch = epoch
    }
}

/// With a span, heard is read from per-chunk playback records; without one, only a barge-in moves it.
public enum OfferPlayback: Equatable, Sendable {
    case pending
    /// Played to its end, or shown on a text-only board.
    case played
    /// With a span the records still decide: a last sentence started before the cut counts as heard.
    case cut
}

/// An ask only an answer ends, so the reply only ever holds one.
public enum HeldOfferChange: Sendable {
    case hold(HeldOffer)
}

public struct TurnContext: Sendable {
    public let request: LLMRequestFrame
    public let utterance: String
    public let turn: Decide.Turn
    public let board: Decide.BoardState
    public let baseContext: VoiceContext.Assembled
    public let context: VoiceContext.Assembled
    public let fileRefs: [VoiceTurnRoutingInput.FileInPlay]
    public let anchor: TurnAnchor?
    /// The selected text, or the clicked block's document.
    public var anchorText: String? = nil
    public let speculativeOn: Bool
    public let thresholds: Decide.Thresholds
    public var questionDropped = false
    /// The late final plan keeps the pause plan, so nothing is withdrawn and a drawing need not
    /// wait.
    public var lateKeepsPause = false
    /// Before the voice's first audio the late plan replaces the pause plan whole; after, `late`
    /// merges.
    public var lateWhole: Task<Decide.TurnPlan?, Never>? = nil
    /// In retrieval order; Jev scores them for the author.
    public var passages: [BoardPassage] = []
    /// So the pass after a recall reads the coverage gate with it.
    public var earlyBoardMemory: Double? = nil

    public var operationID: UUID { request.operationID }
    /// Reply keys the hand-back by this, so a cut turn still running never writes into the next one's.
    public let call = UUID()

    /// A plan is the turn's record before anything runs on it.
    public func record(_ plan: Decide.TurnPlan) {
        TurnRecords.record(TurnRecord(plan: plan, turn: turn, joinedFrom: request.earlierWords,
                                      carriedFrom: TurnWords.carriedFrom(turn.id), attachments: context.attachments))
        if let held = plan.held,
           !TurnRecords.outcomes(for: turn.id).contains(where: { $0.part == held.part && $0.state == held.state }) {
            TurnRecords.append(op: turn.id, held)
        }
    }

    public init(request: LLMRequestFrame, utterance: String, turn: Decide.Turn, board: Decide.BoardState,
                 baseContext: VoiceContext.Assembled, context: VoiceContext.Assembled,
                 fileRefs: [VoiceTurnRoutingInput.FileInPlay], anchor: TurnAnchor?, anchorText: String? = nil,
                 speculativeOn: Bool, thresholds: Decide.Thresholds, questionDropped: Bool = false) {
        self.request = request
        self.utterance = utterance
        self.turn = turn
        self.board = board
        self.baseContext = baseContext
        self.context = context
        self.fileRefs = fileRefs
        self.anchor = anchor
        self.anchorText = anchorText
        self.speculativeOn = speculativeOn
        self.thresholds = thresholds
        self.questionDropped = questionDropped
    }
}

/// The plan explained from its facts, when they change it.
public struct ExplainFacts: Sendable {
    /// `nil` when nothing changes: the gate failed, no main way scored, or Jev answered nothing.
    public let plan: Decide.TurnPlan?
    public let milliseconds: Int
    /// `answer_shape` was process, or a how/why question whose best main-way U reached `explainWayGate`.
    public let passed: Bool
    /// Kept so the pass after a recall is planned on them too.
    public let facts: JevAnswers?

    public init(plan: Decide.TurnPlan?, milliseconds: Int, passed: Bool, facts: JevAnswers? = nil) {
        self.plan = plan
        self.milliseconds = milliseconds
        self.passed = passed
        self.facts = plan == nil ? nil : facts
    }

    public func traceLine(operationID: UUID, applied: String) -> String {
        "[canvas] explain facts op=\(operationID) ms=\(milliseconds) gate=\(passed ? "pass" : "fail") applied=\(applied)"
    }
}

/// Reply reads `landed` before the voice starts and awaits `task` while it speaks.
public struct ExplainFactsWait: Sendable {
    public let task: Task<ExplainFacts, Never>
    private let box: Box

    public init(_ work: @escaping @Sendable () async -> ExplainFacts) {
        let box = Box()
        self.box = box
        self.task = Task {
            let outcome = await work()
            await box.set(outcome)
            return outcome
        }
    }

    public func landed() async -> ExplainFacts? { await box.outcome }

    private actor Box {
        var outcome: ExplainFacts?
        func set(_ value: ExplainFacts) { outcome = value }
    }
}

/// Reply pushes `planFrame` first.
public struct DecidedTurn: Sendable {
    public let plan: Decide.TurnPlan
    public let late: Task<Decide.TurnPlan, Never>?
    public var facts: ExplainFactsWait? = nil
    public let context: TurnContext
    public let recorded: (turn: UUID, versions: Set<Int>)?
    public let lastVersion: (turn: UUID, version: Int)?

    public var planFrame: TurnPlanFrame { TurnPlanFrame(plan: plan, turnID: context.operationID) }

    public init(plan: Decide.TurnPlan, late: Task<Decide.TurnPlan, Never>?, context: TurnContext,
                 recorded: (turn: UUID, versions: Set<Int>)?, lastVersion: (turn: UUID, version: Int)?) {
        self.plan = plan
        self.late = late
        self.context = context
        self.recorded = recorded
        self.lastVersion = lastVersion
    }
}

public struct TurnEnd: Sendable {
    public let utterance: String
    public let said: String
    public let speculativeOn: Bool

    public init(utterance: String, said: String, speculativeOn: Bool) {
        self.utterance = utterance
        self.said = said
        self.speculativeOn = speculativeOn
    }
}

/// Kept by `VoiceTurnNode` until the plan lands.
public struct LateRevisionWait: Sendable {
    public let late: Task<Decide.TurnPlan, Never>
    public let current: Decide.TurnPlan
    public let context: TurnContext
    public let push: Push
    public let endedAt: Date
    public let interruptionsAtEnd: Int

    public init(late: Task<Decide.TurnPlan, Never>, current: Decide.TurnPlan, context: TurnContext, push: Push,
                 endedAt: Date, interruptionsAtEnd: Int) {
        self.late = late
        self.current = current
        self.context = context
        self.push = push
        self.endedAt = endedAt
        self.interruptionsAtEnd = interruptionsAtEnd
    }
}

/// Decide applies it in order: repeat requests, offer, file scoring, the turn's end, the late line.
public struct TurnFinished: Sendable {
    public var canvasRepeats: Set<String> = []
    public var offer: HeldOfferChange?
    public var fileScoring: VoiceTurnRoutingInput?
    public var end: TurnEnd?
    public var lateLine: String?
    public var lateRevision: LateRevisionWait?

    public init(canvasRepeats: Set<String> = [], offer: HeldOfferChange? = nil,
                 fileScoring: VoiceTurnRoutingInput? = nil, end: TurnEnd? = nil, lateLine: String? = nil,
                 lateRevision: LateRevisionWait? = nil) {
        self.canvasRepeats = canvasRepeats
        self.offer = offer
        self.fileScoring = fileScoring
        self.end = end
        self.lateLine = lateLine
        self.lateRevision = lateRevision
    }
}

public struct DecideActivity: Sendable {
    public let currentTurnID: UUID?
    public let speaking: Bool
    public let lastPlaybackEnd: Date
    public let lastActivity: Date

    public init(currentTurnID: UUID?, speaking: Bool, lastPlaybackEnd: Date, lastActivity: Date) {
        self.currentTurnID = currentTurnID
        self.speaking = speaking
        self.lastPlaybackEnd = lastPlaybackEnd
        self.lastActivity = lastActivity
    }
}

/// Each call runs on Decide's actor.
public struct DecideQueries: Sendable {
    public let currentTurnID: @Sendable () async -> UUID?
    public let recalledFiles: @Sendable ([BoardFile]) async -> [BoardFile]
    /// Runs before the reply's `LLMResponseEndFrame`.
    public let finish: @Sendable (TurnFinished) async -> Void

    public init(currentTurnID: @escaping @Sendable () async -> UUID?,
         recalledFiles: @escaping @Sendable ([BoardFile]) async -> [BoardFile],
         finish: @escaping @Sendable (TurnFinished) async -> Void = { _ in }) {
        self.currentTurnID = currentTurnID
        self.recalledFiles = recalledFiles
        self.finish = finish
    }
}

public enum TurnHandoff {
    /// The fixed repeat request, or a best guess this session asked (compared normalised).
    public static func isRepeatRequest(_ text: String, canvasRepeats: Set<String>) -> Bool {
        var plain = text
        if plain.hasPrefix(ConversationMessage.canvasLinePrefix) {
            plain = String(plain.dropFirst(ConversationMessage.canvasLinePrefix.count))
        }
        if Decide.Line.isRepeatRequest(plain) { return true }
        let key = Decide.normalised(plain)
        return !key.isEmpty && canvasRepeats.contains { Decide.normalised($0) == key }
    }

    public static func routerOffer(_ offer: Decide.Offer?) -> VoicePendingOffer? {
        guard let offer, !offer.asked.isEmpty else { return nil }
        return VoicePendingOffer(offer: offer.asked, brief: offer.brief ?? "")
    }

    public static func turnRoutingInput(utterance: String, messages: [ConversationMessage],
                                         context: VoiceContext.Assembled, pendingOffer: VoicePendingOffer?,
                                         operationID: UUID?, afterRecall: Bool = false) -> VoiceTurnRoutingInput {
        VoiceTurnRoutingInput(
            utterance: utterance,
            messages: messages,
            availableContext: context.prompt,
            runningBackgroundTasks: context.inFlightText,
            pendingOffer: pendingOffer,
            afterRecall: afterRecall,
            operationID: operationID
        )
    }
}
