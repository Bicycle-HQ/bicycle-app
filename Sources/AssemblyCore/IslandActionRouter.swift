import Base
import Compose
import Stage
import Foundation

@MainActor
public protocol ConsentAnswering: AnyObject {
    func answerConsentDecision(actionType: String, paramsJSON: String) -> Bool
}

/// Consent, Evidence lines, loop controls, ask presses and `Reveal` guesses are handled here and never become a turn; the rest go to `FollowUpDriver`.
@MainActor
public final class IslandActionRouter {
    private let sessions: any SessionHosting
    private let consents: any ConsentAnswering
    private let evidence: EvidenceOpener
    private let narrator: LoopNarrator
    private let guesses: IslandGuessRecorder
    /// What becomes a turn; a host may hand it to another engine.
    public var followUp: @MainActor (UUID, String, IslandAction) -> Void
    /// The host's one accept entry for an ask button; a host without one drops the press, traced.
    public var pressAsk: ((AskPress) -> Void)?

    public init(sessions: any SessionHosting, consents: any ConsentAnswering, evidence: EvidenceOpener,
                narrator: LoopNarrator, guesses: IslandGuessRecorder, followUps: FollowUpDriver) {
        self.sessions = sessions
        self.consents = consents
        self.evidence = evidence
        self.narrator = narrator
        self.guesses = guesses
        followUp = { boardID, islandID, action in
            Task { await followUps.islandAction(boardID: boardID, islandID: islandID, action: action) }
        }
    }

    public func islandAction(boardID: UUID, islandID: String, action: IslandAction) {
        if consents.answerConsentDecision(actionType: action.actionType, paramsJSON: action.paramsJSON) { return }
        let cwd = sessions.boardFolder(boardID)
        if evidence.openLink(boardID: boardID, islandID: islandID, action: action, cwd: cwd) { return }
        if evidence.islandAction(boardID: boardID, action: action, cwd: cwd) { return }
        if narrator.islandAction(boardID: boardID, islandID: islandID, action: action) { return }
        // A guess goes on the journal only; the next comprehension check reads it as the prior.
        if action.actionType == IslandAction.guessType {
            guesses.recordGuess(boardID: boardID, islandID: islandID, action: action)
            return
        }
        if let press = AskPress.read(action.message) {
            if let pressAsk { pressAsk(press) } else { Trace.line("ask press dropped: no host accepts presses") }
            return
        }
        // Typing in a loop card's answer box is a draft, never a turn.
        if action.actionType == LoopCard.draftActionType {
            if let draft = LoopCard.draft(paramsJSON: action.paramsJSON) {
                if BrainstormStore.shared.session(board: boardID)?.islandID == islandID {
                    BrainstormStore.shared.update(board: boardID) { $0.keepDraft(draft.question, text: draft.text) }
                } else {
                    AgentRunStore.shared.update(board: boardID) { $0.keepDraft(draft.question, text: draft.text) }
                }
            }
            return
        }
        followUp(boardID, islandID, action)
    }
}
