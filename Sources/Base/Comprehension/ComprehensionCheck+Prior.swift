import Foundation

// Declared here so `SignalLedger.latestGuess` can read `Prior`; rubrics and prompts stay in CanvasCore as extensions.
public enum ComprehensionCheck {

    /// The person's latest `Reveal` guess on this board, from the journal row, which keeps the question.
    public struct Prior: Sendable, Equatable {
        /// Verbatim.
        public let question: String
        public let choice: String
        public let correct: Bool

        public init(question: String, choice: String, correct: Bool) {
            self.question = question
            self.choice = choice
            self.correct = correct
        }
    }
}
