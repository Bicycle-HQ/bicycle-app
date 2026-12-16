import Foundation
import Base
import KnowledgeBase

// Reads Decide's route words, so it stays out of the vocabulary file in KnowledgeBase.
extension VoiceTranscriptionVocabulary {
    /// "Used Codex." after "Which agent should I use?" sends the held brief on that route instead of starting a new request; `nil` when the text describes work of its own.
    public static func heldRouteAnswer(brief: String, spokenRoute: BackgroundRoutePreference?)
        -> BackgroundRoutePreference? {
        guard VoiceTranscriptionVocabulary.isRouteOnly(brief) else { return nil }
        if let spokenRoute, !spokenRoute.isEmpty { return spokenRoute }
        guard let parsed = VoiceTool.backgroundRoute(in: DecideProcessor.backgroundRouteFields(in: brief)),
              !parsed.isEmpty else { return nil }
        return parsed
    }
}
