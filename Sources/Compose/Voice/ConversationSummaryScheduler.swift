import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Summarises when the turns since the last summary reach a token budget, not at conversation end. Each regeneration reads every raw turn from the start, never a previous summary, so omissions do not compound.
/// One in flight at a time; a turn landing meanwhile fires on the next turn instead.
public final class ConversationSummaryScheduler: @unchecked Sendable {
    public let budgetTokens: Int
    private let scope: ConversationScope
    private let ledger: any ConversationLedger & TurnIDReading
    private let run: @Sendable (ConversationScope, any ConversationLedger & TurnIDReading) -> ConversationSummarizer.Outcome
    private let onOutcome: (@Sendable (ConversationSummarizer.Outcome) -> Void)?
    private let lock = NSLock()
    private var inFlight = false

    /// About 128k characters: an ordinary conversation never triggers it.
    public static let defaultBudgetTokens = 32_000

    /// `run` regenerates the summary; the Mac's runs `claude -p`.
    public init(scope: ConversationScope,
                ledger: any ConversationLedger & TurnIDReading,
                budgetTokens: Int = ConversationSummaryScheduler.defaultBudgetTokens,
                run: @escaping @Sendable (ConversationScope, any ConversationLedger & TurnIDReading) -> ConversationSummarizer.Outcome,
                onOutcome: (@Sendable (ConversationSummarizer.Outcome) -> Void)? = nil) {
        self.scope = scope
        self.ledger = ledger
        self.budgetTokens = budgetTokens
        self.run = run
        self.onOutcome = onOutcome
    }

    /// Cheap when not due (one indexed query); when due, starts the summariser detached. Returns whether it started.
    @discardableResult
    public func turnRecorded() -> Bool {
        guard let tokens = try? ledger.unsummarisedTokens(scope), tokens >= budgetTokens else { return false }
        lock.lock()
        if inFlight { lock.unlock(); return false }
        inFlight = true
        lock.unlock()

        let scope = scope, ledger = ledger, run = run, onOutcome = onOutcome
        Task.detached(priority: .utility) { [weak self] in
            let outcome = run(scope, ledger)
            onOutcome?(outcome)
            self?.clearInFlight()
        }
        return true
    }

    /// Synchronous: Swift 6 forbids `NSLock` from an async context.
    private func clearInFlight() {
        lock.lock(); inFlight = false; lock.unlock()
    }
}
