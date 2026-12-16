import Foundation

/// Implemented by `SpokenReplyHistory`; the aggregator (Compose) commits through it.
public protocol SpokenReplies: Actor {
    func observe(_ frame: any Frame) async
    func endGeneration() -> (text: String, sawDispatchToolCall: Bool)?
    var lastReplyIsAnUnpromptedQuestion: Bool { get }
    func claimUnheardPrompt() -> Bool
}
