import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

extension Push {
    /// Stamps unnamed `LLMResponseStartFrame`s with `turn`, sends `ReplyFirstTokenFrame` once before the first text, and records each reply's text in `replies`.
    public func stampingReplyStarts(turn: UUID, replies: ReplyTextLedger? = nil) -> Push {
        let outer = self
        let first = FirstTextLatch()
        return Push { frame, direction in
            if let start = frame as? LLMResponseStartFrame, start.turnID == nil || start.replyID == nil {
                let reply = start.replyID ?? UUID()
                replies?.open(reply, turn: turn)
                await outer(LLMResponseStartFrame(turnID: start.turnID ?? turn, replyID: reply), direction)
                return
            }
            if let outcome = frame as? OutcomeFrame, outcome.turn == nil {
                await outer(OutcomeFrame(outcome: outcome.outcome, turn: turn), direction)
                return
            }
            if let text = frame as? LLMTextFrame {
                if first.take() { await outer(ReplyFirstTokenFrame(turnID: turn), direction) }
                replies?.append(text.delta, turn: turn)
            }
            await outer(frame, direction)
        }
    }
}

/// The text of every reply a turn opened, in order; a turn can open more than one. `ReplyProcessor` finds a held offer's line in whichever reply said it.
public final class ReplyTextLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var byTurn: [UUID: [(reply: UUID, text: String)]] = [:]
    private var order: [UUID] = []
    /// An offer is held when its own turn's reply ends, so a few turns suffice.
    private static let kept = 8

    public init() {}

    func open(_ reply: UUID, turn: UUID) {
        lock.lock()
        defer { lock.unlock() }
        if byTurn[turn] == nil {
            order.append(turn)
            while order.count > Self.kept { byTurn[order.removeFirst()] = nil }
        }
        byTurn[turn, default: []].append((reply, ""))
    }

    func append(_ text: String, turn: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard var replies = byTurn[turn], !replies.isEmpty else { return }
        replies[replies.count - 1].text += text
        byTurn[turn] = replies
    }

    public func replies(turn: UUID) -> [(reply: UUID, text: String)] {
        lock.lock()
        defer { lock.unlock() }
        return byTurn[turn] ?? []
    }

    public func newest(turn: UUID) -> (reply: UUID, text: String)? {
        replies(turn: turn).last
    }
}

/// True once: the first text of a turn.
private final class FirstTextLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !taken else { return false }
        taken = true
        return true
    }
}
