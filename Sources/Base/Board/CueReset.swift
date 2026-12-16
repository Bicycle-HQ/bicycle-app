import Foundation

/// Every reset drops parked cues; a new reply or the conversation's end also clears glows, a barge-in keeps them.
public enum CueReset: String, Sendable, Equatable {
    case replyOpened = "new reply"
    case bargeIn = "barge-in"
    case conversationEnded = "conversation ended"
    /// A whiteboard walk resumes after an answer on its paused step; the answer's glows and labels end.
    case walkResumed = "walk resumed"
}
