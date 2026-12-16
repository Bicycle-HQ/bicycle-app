import Foundation
import Testing
@testable import Base
@testable import KnowledgeBase
@testable import Compose
@testable import Work
@testable import TestSupport

/// Three spoken dispatches never dispatched because the recogniser heard "describe … Opus five point five
/// agent", "discuss ground agent" and "GPT-5.6 Sierra".
@Suite("VOI-217 model catalog and dispatch words")
struct ModelCatalogDispatchTests {

    @Test("dispatch defaults are Opus 5.5 and GPT-6 Sol; GPT-6 Luna is listed but is no default")
    func dispatchDefaultsAndLists() {
        #expect(ModelCatalog.Role.dispatchClaude == "claude-opus-5-5")
        #expect(ModelCatalog.Role.memoryManagerClaude == "claude-opus-5-5")
        #expect(ModelCatalog.Role.dispatchCodex == "gpt-6-sol")
        #expect(ModelCatalog.Role.memoryManagerCodex == "gpt-6-sol")

        let claude = ["claude-opus-5-5", "claude-opus-5", "claude-sonnet-5-5", "claude-sonnet-5", "claude-fable-5-1", "claude-haiku-5-5", "claude-haiku-4-5"]
        let codex = ["gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna",
                     "gpt-5.5"]
        #expect(ModelCatalog.claudeDispatch.map(\.id) == claude)
        #expect(ModelCatalog.codexDispatch.map(\.id) == codex)
        #expect(ModelCatalog.claudeLookup.map(\.id) == claude)
        #expect(ModelCatalog.codexLookup.map(\.id) == codex)
        #expect(ModelCatalog.claudeDispatch.first?.name == "Opus 5.5")
        #expect(ModelCatalog.codexDispatch.map(\.name).contains("GPT-6 Luna"))

        typealias R = ModelCatalog.Role
        let defaults = [
            R.voiceClaude, R.voiceOpenAIAPI, R.voiceChatGPTMini, R.voiceChatGPTLuna, R.authoringClaude,
            R.authoringChatGPT, R.digestExtractor, R.conversationSummarizer,
            R.whyExtractor, R.boardNamer, R.dispatchClaude, R.dispatchCodex,
            R.memoryManagerClaude, R.memoryManagerCodex,
        ]
        #expect(!defaults.contains("gpt-6-luna"))
        // Every other default is unchanged.
        #expect(R.voiceChatGPTLuna == "gpt-5.6-luna")
        #expect(R.authoringClaude == "claude-sonnet-5-5")

        // Stored memory-manager choices from before keep their meaning.
        #expect(WorkingMemoryModelChoice(stored: "gpt-5.6-sol") == .gptSol)
        #expect(WorkingMemoryModelChoice(stored: "claude-opus-5") == .claudeOpus)
        #expect(WorkingMemoryModelChoice.gptSol.stored == "gpt-6-sol")
    }

    @Test("each model offers the efforts its CLI lists; max and ultra only where supported")
    func perModelEfforts() {
        let upToMax: [ReasoningEffort] = [.modelDefault, .low, .medium, .high, .xhigh, .max]
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-6-luna") == upToMax)
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-6-sol") == upToMax + [.ultra])
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-6-astra") == upToMax + [.ultra])
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-5.6-terra").contains(.ultra))
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-5.6-sol").contains(.ultra))
        #expect(!ReasoningEffort.available(for: .codex, model: "gpt-5.6-luna").contains(.ultra))
        #expect(ReasoningEffort.available(for: .codex, model: "gpt-5.6-luna").contains(.max))
        let gpt55 = ReasoningEffort.available(for: .codex, model: "gpt-5.5")
        #expect(gpt55 == [.modelDefault, .low, .medium, .high, .xhigh])
        #expect(!gpt55.contains(.max))
        for model in ModelCatalog.claudeDispatch {
            #expect(ReasoningEffort.available(for: .claude, model: model.id) == upToMax, "\(model.id)")
        }

        // A stored level the chosen model does not take is clamped at launch.
        #expect(ReasoningEffort.ultra.flagValue == "ultra")
        #expect(ReasoningEffort.ultra.compatible(for: .codex, model: "gpt-6-luna") == .modelDefault)
        #expect(ReasoningEffort.ultra.compatible(for: .claude, model: "claude-opus-5-5") == .modelDefault)
        #expect(ReasoningEffort.max.compatible(for: .codex, model: "gpt-5.5") == .modelDefault)
        #expect(!ReasoningEffort.availableForSharedDefault(codexModel: "gpt-6-sol").contains(.ultra))
    }

    @Test("the recogniser keyterms come from the catalog and carry the dispatch words")
    func keytermsFromCatalog() {
        let terms = VoiceTranscriptionVocabulary.controlKeywords
        for term in ["dispatch", "send", "background agent", "sub-agent", "subagent",
                     "Opus 5.5", "Claude Opus 5.5", "GPT-6 Sol", "GPT-5.6 Terra", "Haiku 4.5",
                     "Codex", "Claude", "OpenCode", "Pi", "reasoning", "extra high", "max"] {
            #expect(terms.contains(term), "\(term)")
        }
        #expect(Set(terms).count == terms.count, "no keyterm is sent twice")
        for model in ModelCatalog.claudeDispatchModels + ModelCatalog.codexDispatchModels {
            #expect(!model.spokenForms.isEmpty, "\(model.id) has no spoken form")
            #expect(terms.contains(model.name), "\(model.name)")
        }
        let prompt = VoiceTranscriptionVocabulary.promptBlock(memoryKeywords: [])
        #expect(prompt.contains("Opus five point five"))
        #expect(prompt.contains("GPT six Sol"))
    }

    @Test("a misheard dispatch verb is repaired only in the narrow shape, and new models route")
    func dispatchVerbRepairAndRoutes() async {
        let repaired = VoiceTranscriptionVocabulary.repairingDispatchVerb(
            "I want you to discuss ground agent with Opus five point five")
        #expect(repaired == "I want you to dispatch background agent with Opus five point five")
        #expect(VoiceTranscriptionVocabulary.modelID(in: repaired.lowercased()) == "claude-opus-5-5")
        #expect(VoiceTranscriptionVocabulary.repairingDispatchVerb(
            "Describe a sub-agent on GPT-6 Sol to read the logs")
                == "dispatch a sub-agent on GPT-6 Sol to read the logs")

        for unchanged in ["can you describe the Opus five point five agent",
                          "describe the background agent with care",
                          "let's discuss the agent architecture"] {
            #expect(VoiceTranscriptionVocabulary.repairingDispatchVerb(unchanged) == unchanged)
        }

        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt-6 sol") == "gpt-6-sol")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "send it to gpt six sol") == "gpt-6-sol")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt-6 luna") == "gpt-6-luna")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use opus 5.5") == "claude-opus-5-5")
        #expect(VoiceTranscriptionVocabulary.modelID(in: "use gpt five point six sol") == "gpt-5.6-sol")

        // Applied where a spoken turn becomes a request, so the history, the router and the voice model all
        // read the repaired words.
        let store = ConversationHistoryStore()
        let scripted = await ScriptedPipeline.make([UserContextAggregator(store: store, trace: { _ in })])
        await scripted.push(TranscriptionFrame(text: "discuss ground agent with Opus five point five"))
        #expect(await store.messages.last?.text == "dispatch background agent with Opus five point five")
    }
}
