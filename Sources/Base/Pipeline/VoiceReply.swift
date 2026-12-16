import Foundation

/// One parsed model response: what to say, and whether it asked to dispatch.
public struct VoiceReply: Sendable, Equatable {

    public struct Dispatch: Sendable, Equatable {
        public let brief: String
        /// May be empty: the gate then echoes the brief. Never a refusal; an empty `brief` is.
        public let understood: String

        public init(brief: String, understood: String = "") {
            self.brief = brief
            self.understood = understood
        }
    }

    public enum ParseError: Error, Equatable {
        case provider(message: String)
        case unrecognisedShape
    }

    /// May be empty when the model only called a tool.
    public let text: String

    /// Present only for an actionable dispatch.
    public let dispatch: Dispatch?

    /// Why something recognised was not acted on (e.g. a blank brief).
    public let refusalReason: String?

    /// Spelled out so CanvasCore can call it across the module boundary.
    public init(text: String, dispatch: Dispatch?, refusalReason: String?) {
        self.text = text
        self.dispatch = dispatch
        self.refusalReason = refusalReason
    }
}

extension VoiceReply {
    /// Shared by every parser, streaming included, so the wording cannot drift.
    public static let emptyBriefRefusal = "the model asked to dispatch without saying what to do"
}
