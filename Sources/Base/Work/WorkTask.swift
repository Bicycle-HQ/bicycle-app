import Foundation

// A piece of work has an identity; runs belong to it. While a task is open, a confirmation, refinement, cancel
// or question is an event sent to it, never a new run.

public struct WorkTask: Identifiable, Sendable, Equatable {
    /// Same type as `Patch`'s writer, so task actors and board writers share a vocabulary.
    public typealias Actor = Patch.Actor

    public static let person: Actor = .localPerson
    /// The island author asking its `NEEDS:` question.
    public static let author: Actor = .agent("author")
    /// Canvas sending an iteration loop's next message; its refinement reaches the agent verbatim.
    public static let canvas: Actor = .agent("canvas")

    public let id: UUID
    /// In the person's words.
    public var brief: String
    /// Oldest first.
    public var runs: [UUID]
    public var state: TaskState
    public let scope: ConversationScope
    public let verb: LookupVerb
    public let cwd: String
    public let openedBy: Actor
    /// Oldest first.
    public var events: [TaskEvent]
    /// Refinements the running agent could not take; sent as one resumed run when it ends.
    public var pending: [TaskEvent]
    /// nil while open.
    public var finishedAt: Date?
    /// `nil` for work started before tasks existed, by the author, or on a turn routed to no task.
    public var boardTaskID: UUID?
    /// The person asked for results in the board's notepad.
    public var resultsToNotepad = false

    public init(id: UUID, brief: String, runs: [UUID] = [], state: TaskState = .open,
                scope: ConversationScope, verb: LookupVerb, cwd: String,
                openedBy: Actor = WorkTask.person,
                events: [TaskEvent] = [], pending: [TaskEvent] = []) {
        self.id = id
        self.brief = brief
        self.runs = runs
        self.state = state
        self.scope = scope
        self.verb = verb
        self.cwd = cwd
        self.openedBy = openedBy
        self.events = events
        self.pending = pending
    }

    public var isOpen: Bool { state.isOpen }
}

public enum TaskState: String, Sendable, Equatable {
    /// Working, or waiting for its run to start.
    case open
    /// Keeps producing patches (a live query, a monitor); an answered run does not close it.
    case live
    case done
    case failed
    /// The ledger's `timed_out`.
    case timedOut = "timed_out"
    case cancelled

    public var isOpen: Bool { self == .open || self == .live }
}

public enum TaskEvent: Sendable, Equatable {
    case confirm(by: WorkTask.Actor)
    case refine(String, by: WorkTask.Actor)
    case cancel(by: WorkTask.Actor)
    case askAgent(String, by: WorkTask.Actor)
    /// The agent asks before an outside action; consent comes only from the agent asking.
    case needsConsent(Effect, question: String, by: WorkTask.Actor)
    /// A no skips the action; the rest of the task goes on.
    case consentAnswer(granted: Bool, Effect, by: WorkTask.Actor)
    /// A conditional yes: the agent checks or establishes the condition without acting, and reports `consent_condition`.
    case consentCondition(String, Effect, by: WorkTask.Actor)

    public var actor: WorkTask.Actor {
        switch self {
        case let .confirm(by), let .cancel(by): by
        case let .refine(_, by), let .askAgent(_, by): by
        case let .needsConsent(_, _, by), let .consentAnswer(_, _, by): by
        case let .consentCondition(_, _, by): by
        }
    }

    public var name: String {
        switch self {
        case .confirm: "confirm"
        case .refine: "refine"
        case .cancel: "cancel"
        case .askAgent: "askAgent"
        case .needsConsent: "needsConsent"
        case .consentAnswer: "consentAnswer"
        case .consentCondition: "consentCondition"
        }
    }

    /// Reaches a stopped agent by resuming the task (the agent ended its run to ask).
    public var resumesTask: Bool {
        switch self {
        case .refine, .consentAnswer, .consentCondition: true
        case .confirm, .cancel, .askAgent, .needsConsent: false
        }
    }
}

public enum TaskEventOutcome: Sendable, Equatable {
    case delivered(runID: UUID)
    /// The agent cannot take messages mid-run; sent as a resumed run when the named run ends.
    case queued(runID: UUID)
    /// Nothing was running, so a new run resumed the task's session.
    case resumed(runID: UUID)
    case cancelled
    /// Nothing needed to reach an agent.
    case recorded
    case noOpenTask
}

public enum TaskDispatchRoute: Sendable, Equatable {
    case event(TaskEventOutcome)
    case dropConfirmation
    case openTask
    case needsConfirmation
}

/// Written onto the `send_to_session` input by the builder below; the app, which knows the open tasks, resolves it.
public enum TaskProposal: String, Sendable, Equatable {
    case open
    /// New work sent by a yes to a held offer. Never read as a yes to the running task.
    case openFromOffer = "open_from_offer"
    case confirm
    case refine
}
