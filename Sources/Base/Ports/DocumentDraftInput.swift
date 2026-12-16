import Foundation

/// What `DocumentDrafter` reads to draft a document.
public struct DocumentDraftInput: Sendable, Equatable {
    /// Authoritative.
    public var utterance: String
    /// A held request this turn completes. Nil when nothing was held.
    public var heldRequest: String?
    /// Filtered and cut to the last `historyTurns` by `conversationForDraft`.
    public var conversation: [ConversationMessage]
    public var workingMemory: String?
    public var anchoredText: String?
    /// `InFlightDigest`.
    public var inFlight: String?
    public var boardName: String?
    /// The name is a random placeholder ("Velvet Puffin"), not chosen by the person.
    public var boardNameIsPlaceholder: Bool = false
    public var cwd: String?
    /// From the board's central record.
    public var topic: String?
    public var filesInPlay: [String]
    /// Everything the voice model was given this turn, less its speaking rules.
    public var assembledContext: String?
    /// The composer's first input when there is one.
    public var notepad: String?
    /// Shell pattern for the app's log files (debug mode), for an agent asked to read the logs.
    public var appLogs: String? = nil
    /// A brief document is the agent brief, not a model's draft.
    public var brief: TaskBrief.Board? = nil
    /// The turn that asked for the document; a brief document takes what came with its words.
    public var op: UUID? = nil

    public init(utterance: String, heldRequest: String? = nil,
                conversation: [ConversationMessage] = [],
                workingMemory: String? = nil, anchoredText: String? = nil,
                inFlight: String? = nil, boardName: String? = nil, cwd: String? = nil,
                topic: String? = nil, filesInPlay: [String] = [],
                assembledContext: String? = nil, notepad: String? = nil) {
        self.notepad = notepad
        self.assembledContext = assembledContext
        self.topic = topic
        self.filesInPlay = filesInPlay
        self.utterance = utterance
        self.heldRequest = heldRequest
        self.conversation = conversation
        self.workingMemory = workingMemory
        self.anchoredText = anchoredText
        self.inFlight = inFlight
        self.boardName = boardName
        self.cwd = cwd
    }
}

/// Tells a model which board it is on, so a board name is never taken for an outside project.
public enum BoardNameContext {
    public static func line(_ name: String, placeholder: Bool) -> String {
        if placeholder {
            return "Board: \u{201C}\(name)\u{201D}. This is this board's own name, a random placeholder Bicycle gave it when the board was made. It is not a project, product, folder or file. When the person says \u{201C}\(name)\u{201D} they mean this board and this conversation; do not search for it."
        }
        return "Board: \u{201C}\(name)\u{201D}. This is this board's own name. When the person says it they mean this board and this conversation."
    }
}
