import Foundation
import Base
import KnowledgeBase

extension VoiceTranscriptionVocabulary {

    // MARK: - Recognition terms

    /// `promptTerms` is every term for the voice prompt; `recognizerTerms` is the filtered, capped list the recognisers are biased toward.
    public struct RecognitionTerms: Sendable, Equatable {
        public let userTerms: [String]
        public let promptTerms: [String]
        public let recognizerTerms: [String]
        /// No count cap; only `fluxKeyterms`' token budget cuts it, from the end.
        public let fluxTerms: [String]
    }

    /// FluidAudio tightens its thresholds above 10 and 100 terms; each extra term is one more word a greedy decoder can swap in.
    public static let recognizerTermCap = 40

    /// Deepgram rejects a list over 500 tokens; 400 leaves room for a wrong estimate.
    public static let fluxKeytermTokenBudget = 400

    /// ceil(characters / 3) + 1 per term: overcounts English (about four characters a token).
    public static func estimatedKeytermTokens(_ terms: [String]) -> Int {
        terms.reduce(0) { $0 + ($1.count + 2) / 3 + 1 }
    }

    /// User keywords come first, so they are the last dropped.
    public static func fluxKeyterms(_ terms: [String]) -> [String] {
        var used = 0
        var kept: [String] = []
        for term in terms {
            used += estimatedKeytermTokens([term])
            guard used <= fluxKeytermTokenBudget else { break }
            kept.append(term)
        }
        return kept
    }

    public static func fluxUserKeywordCount(_ userKeywords: [String]) -> Int {
        let terms = recognitionTerms(userKeywords: userKeywords, projectTerms: [])
        return min(terms.userTerms.count, fluxKeyterms(terms.recognizerTerms).count)
    }

    /// Common words a biased recogniser writes over ordinary speech; the prompt still sees them.
    static let recognizerStoplist: Set<String> = [
        "send", "low", "medium", "high", "max", "ultra", "reasoning",
        "extra high", "model default",
    ]

    /// Nemotron's bias skips them too.
    static let recognizerMinimumLetters = 3

    /// The person's keywords skip the filter and the cap.
    public static func recognitionTerms(userKeywords: [String], projectTerms: [String]) -> RecognitionTerms {
        let prompt = promptTerms(userKeywords: userKeywords, projectTerms: projectTerms)
        let user = prompt.userTerms
        var seen = Set(user.map { $0.lowercased() })
        func unique(_ terms: [String]) -> [String] {
            terms.compactMap { raw in
                let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty, seen.insert(term.lowercased()).inserted else { return nil }
                return term
            }
        }
        let control = unique(controlKeywords)
        let project = unique(projectTerms)

        func isDistinctive(_ term: String) -> Bool {
            (term == "Pi" || term.filter(\.isLetter).count >= recognizerMinimumLetters)
                && !recognizerStoplist.contains(term.lowercased())
        }
        let distinctiveControl = control.filter(isDistinctive)
        let distinctiveProject = project.filter(isDistinctive)
        let distinctive = distinctiveControl + distinctiveProject
        let room = max(0, recognizerTermCap - user.count)
        var fluxSeen = Set((user + distinctiveControl).map { $0.lowercased() })
        let spoken = spokenModelVariants.filter { fluxSeen.insert($0.lowercased()).inserted }
        return RecognitionTerms(
            userTerms: user,
            promptTerms: prompt.promptTerms,
            recognizerTerms: user + distinctive.prefix(room),
            fluxTerms: user + distinctiveControl + spoken + distinctiveProject)
    }

    /// Flux only: Flux keyterms are phrases, so spoken versions ("five point five") can be boosted; Nemotron keeps written forms.
    public static let spokenModelVariants: [String] = {
        let models = ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels
        var seen = Set<String>()
        return models.flatMap(\.spokenForms).filter { form in
            form.contains(" point ") && seen.insert(form.lowercased()).inserted
        }
    }()
}
