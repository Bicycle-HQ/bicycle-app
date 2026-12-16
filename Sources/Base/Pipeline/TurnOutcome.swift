import Foundation

/// What a turn ended as. Every processor reports it through `OutcomeFrame`.
public enum TurnOutcome: Sendable, Equatable {
    /// No turn happened (e.g. audio with no words). Not an error: render as nothing; `VoiceModel.apply` maps it to `.ready`.
    case idle
    /// `reply.text` is ready for a Speak button.
    case answered(VoiceReply)
    /// Confirmed and delivered. Produced only by `DispatchSink`. `announces`: see `DispatchAnnouncement`.
    case dispatched(brief: String, spoken: String, announces: DispatchAnnouncement)
    /// An equivalent request is already running; Canvas keeps it rather than starting a second.
    case continuingExistingResearch(brief: String)
    /// A one-off agent was sent; the model's own sentence is the announcement. The answer comes via `CompletionAnnouncer`.
    case lookingUp(brief: String)
    /// The reason is written to be shown to a person.
    case failed(String)
    /// Abandoned mid-flight; its output is discarded. Only the person's own reasons render quietly.
    case abandoned(TurnAbandonedReason)

    /// Nil if not abandoned.
    public var abandonedReason: TurnAbandonedReason? {
        if case let .abandoned(reason) = self { return reason }
        return nil
    }

    public var isAbandoned: Bool { abandonedReason != nil }

    /// Default for `announces` (associated values cannot have defaults).
    public nonisolated static func dispatched(brief: String, spoken: String) -> TurnOutcome {
        .dispatched(brief: brief, spoken: spoken, announces: .replace)
    }
}
