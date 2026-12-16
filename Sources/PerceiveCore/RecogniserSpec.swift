import Foundation
import Base
import KnowledgeBase

/// The one place the recogniser is chosen; reads nothing but its arguments.
public enum RecogniserSpec: Sendable, Equatable {
    case eou(chunkSize: StreamingChunkSizeChoice, placement: ASRPlacementChoice)
    /// Takes no placement: uses FluidAudio's default configuration.
    case parakeet
    /// `customDirectory` is `nil` for the managed cache.
    case nemotron(
        customDirectory: URL?,
        chunkSize: NemotronChunkSizeChoice,
        language: NemotronLanguageChoice,
        placement: ASRPlacementChoice)
    case bicycleCloud

    /// `model` overrides `tuning.asrModel`; the other parameters always come from `tuning`.
    public static func resolve(
        model: ASRModelChoice? = nil,
        tuning: VoiceTuningSettings,
        nemotronCustomDirectory: URL?
    ) -> RecogniserSpec {
        switch model ?? tuning.asrModel {
        case .eou:
            return .eou(chunkSize: tuning.streamingChunkSize, placement: tuning.asrPlacement)
        case .parakeet:
            return .parakeet
        case .nemotron:
            return .nemotron(
                customDirectory: nemotronCustomDirectory,
                chunkSize: tuning.nemotronChunkSize,
                language: tuning.nemotronLanguage,
                placement: tuning.asrPlacement)
        case .bicycleCloud:
            return .bicycleCloud
        }
    }
}

extension RecogniserSpec {
    /// Nemotron gets keywords only when the person has their own, since a vocabulary forces the
    /// slower decoder. Flux is cut to `fluxKeytermTokenBudget` (Deepgram rejects over 500 tokens);
    /// EOU and Parakeet take none.
    public func recognitionVocabulary(_ terms: VoiceTranscriptionVocabulary.RecognitionTerms) -> [String]? {
        switch self {
        case .nemotron: terms.userTerms.isEmpty ? nil : terms.recognizerTerms
        case .bicycleCloud: VoiceTranscriptionVocabulary.fluxKeyterms(terms.fluxTerms)
        case .eou, .parakeet: nil
        }
    }
}
