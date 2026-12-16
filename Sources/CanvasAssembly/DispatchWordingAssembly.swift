import Base
import KnowledgeBase
import Decide
import Compose
import Work

@MainActor
package struct DispatchWordingAssembly: DispatchWording {
    package init() {}

    package func taskEventLine(for outcome: TaskEventOutcome, proposal: TaskProposal?, words: String) -> String? {
        TaskEvent.spokenLine(for: outcome, proposal: proposal, words: words)
    }

    package var backgroundWorkNotice: String { ReplyProcessor.backgroundWorkNotice }

    package func heldRouteAnswer(brief: String, spokenRoute: BackgroundRoutePreference?) -> BackgroundRoutePreference? {
        VoiceTranscriptionVocabulary.heldRouteAnswer(brief: brief, spokenRoute: spokenRoute)
    }
}
