import Base
import KnowledgeBase
import Foundation

/// Never a turn: nothing is said or authored.
@MainActor
public struct IslandGuessRecorder {
    private let registry: CanvasCoordinatorRegistry
    private let signals: SignalLedger?

    public init(registry: CanvasCoordinatorRegistry, signals: SignalLedger?) {
        self.registry = registry
        self.signals = signals
    }

    /// The question is read now, the only moment the document is certainly the one answered; none found is traced and dropped.
    public func recordGuess(boardID: UUID, islandID: String, action: IslandAction) {
        guard let guess = IslandGuess(paramsJSON: action.paramsJSON) else {
            Trace.line("island guess id=\(islandID) unreadable params")
            return
        }
        let held = registry.coordinator(for: boardID)?.document[islandID]?.island?.document
        guard let text = held?.text,
              let question = IslandGuess.question(of: guess.statementID, in: text) else {
            Trace.line("island guess id=\(islandID) statement=\(guess.statementID) no question found")
            return
        }
        var runID: UUID?
        if case let .activity(id)? = held?.source { runID = id }
        Trace.line(
            "island guess id=\(islandID) statement=\(guess.statementID) correct=\(guess.correct)"
        )
        do {
            try signals?.recordGuess(guess, question: question, islandID: islandID,
                                     runID: runID, boardID: boardID)
        } catch {
            // Traced, never raised at the person: the answer is theirs either way.
            Trace.line("island guess id=\(islandID) not recorded — \(error.localizedDescription)")
        }
    }
}
