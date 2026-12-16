import Foundation
import Testing
@testable import Base
@testable import Runtime

/// A list where we know the models, a box where we do not.
struct ModelChoiceSettingsTests {

    // MARK: - The override

    /// Empty means "whatever this route pins", which is what every install written before this key has.
    @Test("an unset override leaves each hosted route on its own pinned model")
    func unsetOverrideKeepsThePin() {
        for choice in VoiceModelChoice.allCases where choice != .customEndpoint && choice != .cursorAgent {
            let settings = VoiceTuningSettings(firstChunkCharacters: 40, modelChoice: choice)
            #expect(settings.voiceModelID == choice.modelID,
                    "\(choice) moved off its pinned id with no override set")
        }
    }

    @Test("the Cursor route sends the background agent model when no override is set")
    func cursorRouteUsesLookupModel() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .cursorAgent,
            cursorLookupModel: "composer-2.5-fast"
        )
        #expect(settings.voiceModelID == "composer-2.5-fast")
    }

    /// The whole point: a person on the Claude route can ask for Sonnet.
    @Test("an override is the model id a hosted route actually sends")
    func overrideWins() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .claudeHaiku,
            voiceModelOverride: "claude-sonnet-5"
        )
        #expect(settings.voiceModelID == "claude-sonnet-5")
    }

    /// The custom route's id comes from `voiceEndpointModel` and always has.
    @Test("the custom route still reads its own model box, not the override")
    func customRouteIgnoresTheOverride() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            voiceEndpointModel: "mercury-2.5",
            voiceModelOverride: "claude-sonnet-5"
        )
        #expect(settings.voiceModelID == "mercury-2.5")
    }

    /// The reason `changingAuthoringRoute` resets the card model, one lane over: a Claude id left in the box
    /// and pointed at a ChatGPT endpoint 404s, and the failure reads as a broken feature rather than a stale
    /// field.
    @Test("moving the voice route drops an override typed for the old one")
    func changingTheRouteClearsTheOverride() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .claudeHaiku,
            voiceModelOverride: "claude-opus-5"
        )
        let moved = settings.changingVoiceRoute(to: .gpt54MiniChatGPT)
        #expect(moved.modelChoice == .gpt54MiniChatGPT)
        #expect(moved.voiceModelOverride.isEmpty)
        #expect(moved.voiceModelID == VoiceModelChoice.gpt54MiniChatGPT.modelID)
    }

    /// Re-selecting the route already chosen is not a change and must leave the box alone, so a redundant
    /// click cannot silently discard work.
    @Test("re-selecting the same voice route keeps the override")
    func reselectingTheSameRouteKeepsTheOverride() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .claudeHaiku,
            voiceModelOverride: "claude-opus-5"
        )
        #expect(settings.changingVoiceRoute(to: .claudeHaiku).voiceModelOverride
                == "claude-opus-5")
    }

    /// The key has to survive the trip through the string rows the store keeps, or it is a setting that
    /// silently reverts on next launch.
    @Test("the override round-trips through the voice config's rows")
    func overrideRoundTrips() {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .claudeHaiku,
            voiceModelOverride: "claude-sonnet-5"
        )
        let config = VoiceLLMConfig(settings)
        #expect(VoiceLLMConfig(rows: config.rows) == config)
        #expect(VoiceLLMConfig(rows: config.rows).voiceModelOverride == "claude-sonnet-5")
        #expect(VoiceLLMConfig.fieldNames.contains("voiceModelOverride"))
    }

    /// A settings file written before this key must load as "no override", not fail to decode — the rule
    /// every field added after the first follows.
    @Test("a settings file written before the override key loads without one")
    func absentKeyDecodesAsNoOverride() throws {
        let json = Data(#"{"firstChunkCharacters":40,"modelChoice":"claudeHaiku"}"#.utf8)
        let decoded = try JSONDecoder().decode(VoiceTuningSettings.self, from: json)
        #expect(decoded.voiceModelOverride.isEmpty)
        #expect(decoded.voiceModelID == "claude-haiku-4-5")
    }

    // MARK: - The catalogue

    /// Every option is labelled with what it is FOR, not just its id.
    @Test("every catalogue option carries a purpose, not only an id")
    func everyOptionSaysWhatItIsFor() {
        let lists = [
            ModelCatalog.claudeVoice, ModelCatalog.chatGPTVoice, ModelCatalog.openAIAPIVoice,
            ModelCatalog.claudeCards, ModelCatalog.chatGPTCards,
            ModelCatalog.claudeLookup, ModelCatalog.codexLookup,
        ]
        for list in lists {
            #expect(!list.isEmpty)
            for option in list {
                #expect(!option.id.isEmpty)
                #expect(!option.purpose.isEmpty, "\(option.id) has no purpose")
                #expect(option.label.contains(option.id))
            }
        }
    }

    /// A dropdown whose list did not contain the value already stored would silently move somebody to a
    /// different model the first time they opened Settings.
    @Test("every shipped default appears in the list it is chosen from")
    func defaultsAreOfferedByTheirOwnList() {
        #expect(ModelCatalog.claudeVoice.contains { $0.id == VoiceModelChoice.claudeHaiku.modelID })
        #expect(ModelCatalog.openAIAPIVoice.contains {
            $0.id == VoiceModelChoice.gpt41MiniAPI.modelID
        })
        #expect(ModelCatalog.chatGPTVoice.contains {
            $0.id == VoiceModelChoice.gpt54MiniChatGPT.modelID
        })
        #expect(ModelCatalog.chatGPTVoice.contains {
            $0.id == VoiceModelChoice.gpt56LunaChatGPT.modelID
        })
        #expect(ModelCatalog.claudeCards.contains {
            $0.id == VoiceTuningSettings.defaultAuthoringModel
        })
        #expect(ModelCatalog.chatGPTCards.contains {
            $0.id == VoiceTuningSettings.defaultChatGPTAuthoringModel
        })
        #expect(ModelCatalog.claudeLookup.contains {
            $0.id == VoiceTuningSettings.defaultLookupModel
        })
        #expect(ModelCatalog.codexLookup.contains {
            $0.id == VoiceTuningSettings.defaultCodexLookupModel
        })
    }

    /// The list a voice route is chosen from follows the route, so a Claude id can never be offered for a
    /// ChatGPT endpoint.
    @Test("each voice route offers only its own provider's models")
    func voiceRoutesOfferTheirOwnModels() {
        #expect(ModelCatalog.voiceOptions(for: .claudeHaiku).allSatisfy {
            $0.id.hasPrefix("claude-")
        })
        #expect(ModelCatalog.voiceOptions(for: .gpt54MiniChatGPT).allSatisfy {
            $0.id.hasPrefix("gpt-")
        })
        #expect(ModelCatalog.voiceOptions(for: .gpt56LunaChatGPT).allSatisfy {
            $0.id.hasPrefix("gpt-")
        })
        // The custom endpoint has no list, and that is the point: Canvas cannot know what a self-hosted model
        // calls itself, and a list there would be fiction.
        #expect(ModelCatalog.voiceOptions(for: .customEndpoint).isEmpty)
    }

    @Test("each card route offers only its own provider's models")
    func cardRoutesOfferTheirOwnModels() {
        #expect(ModelCatalog.cardOptions(for: .claudeAccount).allSatisfy {
            $0.id.hasPrefix("claude-")
        })
        #expect(ModelCatalog.cardOptions(for: .chatGPTAccount).allSatisfy {
            $0.id.hasPrefix("gpt-")
        })
        #expect(ModelCatalog.cardOptions(for: .customEndpoint).isEmpty)
    }
}
