import Foundation

// `HoldTargetFrame` stays in CanvasCore (CoreFrames.swift) because `PendingVisual` is behaviour.

/// The block ids offered to the model for this reply, pushed before its first text. `nil` means none was offered.
public struct CueTableFrame: Frame {
    public let table: CueTable?
    public init(table: CueTable?) { self.table = table }
}
public struct DispatchFrame: Frame {                                            // confirmed
    public let brief: String
    public let operationID: UUID?
    /// Board snapshot at dispatch, separate from `brief`: the harness decides whether it is relevant.
    public let screenContext: String?
    /// Carried so `DispatchSink` and the dispatcher never re-derive it.
    public let kind: DispatchKind
    /// False when the policy sent without asking; `DispatchSink` says which happened.
    public let askedFirst: Bool
    public let originIslandID: String?
    /// The document (and block) the answer belongs inside; nil mints a new island. `originIslandID` is only where the arrow starts.
    public let subjectIslandID: String?
    public let subjectBlockID: String?
    /// Who is asking, in the voice model's words. `nil` on a board's first question; the author uses the default reader.
    public let reader: String?
    /// How they asked to understand it, and their own words. `nil` when the question did not say.
    public let form: DispatchForm?
    public let said: String?
    /// `nil` on the model's own call.
    public let presentation: JevAnswers.Presentation?
    /// `nil` when absent or unrecognised.
    public let intent: DispatchIntent?
    /// Kept separate from the brief so a route preference never becomes part of the task.
    public let backgroundRoute: BackgroundRoutePreference?
    /// The dispatching turn's words (and a completed held request's): the agent brief's words.
    public let utterance: String?
    public let heldRequest: String?
    /// New work or an event for the running task; the app decides. Nil on the model's own call.
    public let taskProposal: TaskProposal?
    /// Read by `BriefReviewPolicy`. Nil on the model's own call.
    public let review: BriefReviewSignals?
    public let usesNotepad: Bool
    public let notepadOutput: Bool
    /// 1 is a plain run.
    public let iterations: Int

    public init(brief: String, kind: DispatchKind = .work, askedFirst: Bool = true,
                originIslandID: String? = nil,
                subjectIslandID: String? = nil, subjectBlockID: String? = nil,
                reader: String? = nil, form: DispatchForm? = nil, said: String? = nil,
                intent: DispatchIntent? = nil, screenContext: String? = nil,
                backgroundRoute: BackgroundRoutePreference? = nil,
                utterance: String? = nil, heldRequest: String? = nil,
                operationID: UUID? = nil,
                taskProposal: TaskProposal? = nil, review: BriefReviewSignals? = nil,
                presentation: JevAnswers.Presentation? = nil,
                usesNotepad: Bool = false, notepadOutput: Bool = false, iterations: Int = 1) {
        self.notepadOutput = notepadOutput
        self.iterations = max(1, iterations)
        self.usesNotepad = usesNotepad
        self.presentation = presentation
        self.taskProposal = taskProposal
        self.review = review
        self.brief = brief
        self.operationID = operationID
        self.utterance = utterance
        self.heldRequest = heldRequest
        self.screenContext = screenContext
        self.kind = kind
        self.askedFirst = askedFirst
        self.originIslandID = originIslandID
        self.subjectIslandID = subjectIslandID
        self.subjectBlockID = subjectBlockID
        self.reader = reader
        self.form = form
        self.said = said
        self.intent = intent
        self.backgroundRoute = backgroundRoute
    }
}

/// Moves a running task to a different harness, model or effort; it is re-sent from its own stored brief.
public struct BackgroundTaskRerouteFrame: Frame {
    /// The open task Decide named; nil means the most recent run.
    public let task: UUID?
    /// Empty means no route word was heard: the app asks rather than re-sending to the same route.
    public let route: BackgroundRoutePreference
    public let operationID: UUID?

    public init(task: UUID?, route: BackgroundRoutePreference, operationID: UUID? = nil) {
        self.task = task
        self.route = route
        self.operationID = operationID
    }
}

/// Nil fields keep the selected harness's default.
public struct BackgroundRoutePreference: Sendable, Equatable, Codable {
    public let harness: BackgroundHarness?
    public let model: String?
    public let effort: ReasoningEffort?

    public init(harness: BackgroundHarness? = nil, model: String? = nil,
                effort: ReasoningEffort? = nil) {
        self.harness = harness
        self.model = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.effort = effort
    }

    public var isEmpty: Bool { harness == nil && model?.isEmpty != false && effort == nil }

    /// Does not substitute unknown models or fix contradictions; callers must ask rather than dispatch.
    public var request: BackgroundRouteRequest {
        BackgroundRouteRequest(harness: harness,
                               model: model.flatMap(BackgroundModelCatalog.model(id:)),
                               effort: effort)
    }

    public var hasUnsupportedModel: Bool {
        guard let model, !model.isEmpty else { return false }
        return BackgroundModelCatalog.model(id: model)?.isDispatchSupported != true
    }
}

/// `.work` goes into the live session; `.lookup` is a one-off fork. The voice model only produces `.lookup`.
public enum DispatchKind: Sendable, Equatable, Codable {
    case work
    case lookup(LookupVerb)

    /// `nil` for work.
    public var lookupVerb: LookupVerb? {
        if case let .lookup(verb) = self { return verb }
        return nil
    }
}

public struct OutcomeFrame: Frame {
    public let outcome: TurnOutcome
    /// `SpeakerSink` frees this turn's floor claim when no reply opened for it.
    public let turn: UUID?
    public init(outcome: TurnOutcome, turn: UUID? = nil) {
        self.outcome = outcome
        self.turn = turn
    }
}
