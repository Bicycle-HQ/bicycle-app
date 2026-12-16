import Foundation
import Testing
@testable import Base

/// Which account pays for an authoring job, and which model it asks for. `authoringModel` has always been
/// free text, and deliberately: pinning it to an enum would mean a code change every time a better model
/// ships.
struct AuthoringRouteSettingsTests {

    // MARK: - Defaults and back-compat

    @Test("a fresh install authors on the Claude account, unchanged")
    func freshInstallKeepsTheClaudeRoute() {
        let settings = VoiceTuningSettings(firstChunkCharacters: 40)
        #expect(settings.authoringRoute == .claudeAccount)
        #expect(settings.authoringModel == "claude-sonnet-5")
        #expect(settings.authoringEndpointBaseURL.isEmpty)
    }

    /// Since the look-up default is the dispatch default (Opus 5.5), and the Claude route's authoring default
    /// is unchanged.
    @Test("the Claude route's authoring default is its own literal")
    func lookupDefaultStillFollowsAuthoring() {
        #expect(AuthoringRoute.claudeAccount.defaultModel == VoiceTuningSettings.defaultAuthoringModel)
    }

    @Test("each route names the model it falls back to")
    func eachRouteHasItsOwnDefault() {
        #expect(AuthoringRoute.claudeAccount.defaultModel == "claude-sonnet-5")
        #expect(AuthoringRoute.chatGPTAccount.defaultModel == "gpt-5.6-terra")
        // Nothing sensible to guess: the endpoint is the person's own, and a fabricated id would fail as a
        // 404 rather than as "you have not finished filling this in".
        #expect(AuthoringRoute.customEndpoint.defaultModel == nil)
    }

    /// A settings file written before this ticket has no `authoringRoute` key.
    @Test("a settings file with no route decodes to the Claude route")
    func oldSettingsFileDecodesToClaude() throws {
        let json = """
        {"firstChunkCharacters":40,"authoringEnabled":true,"authoringModel":"claude-opus-5"}
        """
        let settings = try JSONDecoder().decode(VoiceTuningSettings.self, from: Data(json.utf8))
        #expect(settings.authoringRoute == .claudeAccount)
        #expect(settings.authoringModel == "claude-opus-5")
    }

    /// One unreadable field is one field lost, never the file — the rule `decodeEnumIfPresent` exists for. A
    /// route from a build with one more case must not discard the model beside it.
    @Test("a route this build has never heard of loses the route, not the file")
    func unknownRouteKeepsTheRestOfTheFile() throws {
        let json = """
        {"firstChunkCharacters":40,"authoringRoute":"someFutureRoute","authoringModel":"mercury-3"}
        """
        let settings = try JSONDecoder().decode(VoiceTuningSettings.self, from: Data(json.utf8))
        #expect(settings.authoringRoute == .claudeAccount)
        #expect(settings.authoringModel == "mercury-3")
    }

    @Test("the route and the base URL round-trip through the file")
    func routeAndBaseURLRoundTrip() throws {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai"
        )
        let data = try JSONEncoder().encode(settings)
        let back = try JSONDecoder().decode(VoiceTuningSettings.self, from: data)
        #expect(back.authoringRoute == .customEndpoint)
        #expect(back.authoringModel == "mercury-2.5")
        #expect(back.authoringEndpointBaseURL == "https://api.inceptionlabs.ai")
    }

    /// The key is the one thing that must never reach this file.
    @Test("no API key field exists to write a secret into")
    func settingsFileCarriesNoSecret() throws {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai"
        )
        let json = try #require(String(data: try JSONEncoder().encode(settings), encoding: .utf8))
        #expect(!json.lowercased().contains("apikey"))
        #expect(!json.lowercased().contains("secret"))
    }

    // MARK: - Empty means the route's default

    @Test("an empty model box falls back to the route's own default")
    func emptyModelFallsBackPerRoute() {
        let claude = VoiceTuningSettings(firstChunkCharacters: 40,
                                         authoringRoute: .claudeAccount, authoringModel: "  ")
        #expect(claude.authoringModel == "claude-sonnet-5")

        let chatGPT = VoiceTuningSettings(firstChunkCharacters: 40,
                                          authoringRoute: .chatGPTAccount, authoringModel: "")
        #expect(chatGPT.authoringModel == "gpt-5.6-terra")
    }

    /// The custom route has no default to fall back to, so an empty box stays empty and
    /// `isAuthoringConfigured` is what reports it.
    @Test("an empty model box on the custom route stays empty")
    func emptyModelOnCustomRouteStaysEmpty() {
        let custom = VoiceTuningSettings(firstChunkCharacters: 40,
                                         authoringRoute: .customEndpoint, authoringModel: "")
        #expect(custom.authoringModel.isEmpty)
    }

    // MARK: - Changing the route

    /// Switching from Claude to ChatGPT with `claude-sonnet-5` left in the box points a Claude id at an
    /// endpoint that will 404, and the failure reads as a broken feature rather than a stale field.
    @Test("changing the route resets the model to that route's default")
    func changingRouteResetsTheModel() {
        let before = VoiceTuningSettings(firstChunkCharacters: 40,
                                         authoringRoute: .claudeAccount,
                                         authoringModel: "claude-opus-5")
        let after = before.changingAuthoringRoute(to: .chatGPTAccount)
        #expect(after.authoringRoute == .chatGPTAccount)
        #expect(after.authoringModel == "gpt-5.6-terra")
    }

    @Test("changing to the custom route clears the model rather than guessing")
    func changingToCustomClearsTheModel() {
        let before = VoiceTuningSettings(firstChunkCharacters: 40,
                                         authoringRoute: .claudeAccount,
                                         authoringModel: "claude-opus-5")
        let after = before.changingAuthoringRoute(to: .customEndpoint)
        #expect(after.authoringModel.isEmpty)
    }

    /// Re-selecting the route already chosen is not a change, and wiping a typed override on a redundant
    /// click would lose work the person did.
    @Test("re-selecting the same route leaves a typed model alone")
    func reselectingTheSameRouteKeepsTheModel() {
        let before = VoiceTuningSettings(firstChunkCharacters: 40,
                                         authoringRoute: .claudeAccount,
                                         authoringModel: "claude-opus-5")
        #expect(before.changingAuthoringRoute(to: .claudeAccount).authoringModel == "claude-opus-5")
    }

    /// Everything else in the file survives a route change.
    @Test("a route change leaves every other setting where it was")
    func routeChangeTouchesNothingElse() {
        let before = VoiceTuningSettings(firstChunkCharacters: 77,
                                         authoringRoute: .claudeAccount,
                                         authoringModel: "claude-opus-5",
                                         lookupModel: "claude-haiku-4-5")
        let after = before.changingAuthoringRoute(to: .chatGPTAccount)
        #expect(after.firstChunkCharacters == 77)
        #expect(after.lookupModel == "claude-haiku-4-5")
        #expect(after.authoringEnabled == before.authoringEnabled)
    }

    // MARK: - Whether the route can actually run

    /// A half-filled custom route is the one state where "authoring is on" and "authoring can run" disagree,
    /// and Settings needs to say so before the first island fails.
    @Test("a custom route is unconfigured until it has both a host and a model")
    func customRouteNeedsBothFields() {
        let neither = VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: .customEndpoint)
        #expect(!neither.isAuthoringConfigured)

        let hostOnly = VoiceTuningSettings(
            firstChunkCharacters: 40, authoringRoute: .customEndpoint,
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai")
        #expect(!hostOnly.isAuthoringConfigured)

        let both = VoiceTuningSettings(
            firstChunkCharacters: 40, authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai")
        #expect(both.isAuthoringConfigured)
    }

    /// The two hosted routes always have a model, so they are always configured as far as the FILE is concerned.
    @Test("the hosted routes are configured by construction")
    func hostedRoutesAreAlwaysConfigured() {
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: .claudeAccount)
            .isAuthoringConfigured)
        #expect(VoiceTuningSettings(firstChunkCharacters: 40, authoringRoute: .chatGPTAccount)
            .isAuthoringConfigured)
    }

    // MARK: - Two lanes, two hosts

    /// Shipped one host shared by both lanes.
    @Test("the voice lane can point at a host of its own")
    func voiceLaneCanHaveItsOwnHost() {
        let split = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "gemma-4-26b-a4b-it",
            voiceEndpointBaseURL: "https://api.autoloops.ai/v1"
        )
        #expect(split.resolvedVoiceEndpointBaseURL == "https://api.autoloops.ai/v1")
        #expect(split.authoringEndpointBaseURL == "https://api.inceptionlabs.ai")
        #expect(!split.voiceSharesAuthoringEndpoint)
        #expect(split.isVoiceEndpointConfigured)
    }

    /// The one-account install stays a one-field install.
    @Test("an empty voice host falls back to the authoring host, and shares its key")
    func emptyVoiceHostFallsBack() {
        let shared = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "mercury-2.5"
        )
        #expect(shared.resolvedVoiceEndpointBaseURL == "https://api.inceptionlabs.ai")
        #expect(shared.voiceSharesAuthoringEndpoint)
    }

    /// The same host typed into both fields is still one host.
    @Test("the same host in both fields still counts as shared")
    func identicalHostsCountAsShared() {
        let same = VoiceTuningSettings(
            firstChunkCharacters: 40,
            authoringRoute: .customEndpoint,
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointBaseURL: "https://api.inceptionlabs.ai"
        )
        #expect(same.voiceSharesAuthoringEndpoint)
    }

    /// A voice route with a model and no host anywhere is half-filled, and Settings has to say so before Talk fails.
    @Test("a voice route with no host anywhere is unconfigured")
    func voiceRouteNeedsAHostSomewhere() {
        let neither = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            voiceEndpointModel: "mercury-2.5"
        )
        #expect(!neither.isVoiceEndpointConfigured)
    }

    // MARK: - Reasoning effort

    /// Opposite defaults on purpose.
    @Test("voice defaults to low effort and authoring to medium")
    func effortDefaultsRunOppositeWays() {
        let fresh = VoiceTuningSettings(firstChunkCharacters: 40)
        #expect(fresh.voiceEndpointEffort == .low)
        #expect(fresh.authoringEndpointEffort == .medium)
    }

    /// An endpoint that has never heard of `reasoning_effort` may refuse the request rather than ignore the
    /// field, so "send nothing" has to be expressible.
    @Test("the endpoint default sends no field at all")
    func endpointDefaultSendsNothing() {
        #expect(EndpointReasoningEffort.endpointDefault.wireValue == nil)
        #expect(EndpointReasoningEffort.medium.wireValue == "medium")
        #expect(EndpointReasoningEffort.instant.wireValue == "instant")
    }

    /// Inception's scale, not the CLI dispatch scale.
    @Test("the endpoint scale is Inception's, not the CLI's")
    func scaleIsTheEndpointsOwn() {
        #expect(EndpointReasoningEffort.allCases.map(\.rawValue)
            == ["endpointDefault", "instant", "low", "medium", "high"])
    }

    @Test("both efforts round-trip through the file")
    func effortsRoundTrip() throws {
        let settings = VoiceTuningSettings(
            firstChunkCharacters: 40,
            voiceEndpointEffort: .instant,
            authoringEndpointEffort: .high
        )
        let back = try JSONDecoder().decode(
            VoiceTuningSettings.self, from: try JSONEncoder().encode(settings))
        #expect(back.voiceEndpointEffort == .instant)
        #expect(back.authoringEndpointEffort == .high)
    }

    /// A file written has neither key, and must load as the defaults rather than fail to decode.
    @Test("a file with no effort keys decodes to the defaults")
    func oldFileGetsTheDefaults() throws {
        let json = """
        {"firstChunkCharacters":40,"authoringRoute":"customEndpoint","authoringModel":"mercury-2.5"}
        """
        let settings = try JSONDecoder().decode(VoiceTuningSettings.self, from: Data(json.utf8))
        #expect(settings.voiceEndpointEffort == .low)
        #expect(settings.authoringEndpointEffort == .medium)
        #expect(settings.voiceEndpointBaseURL.isEmpty)
    }

    // MARK: - The field that gets dropped

    /// Every stored property, named once, so adding one fails HERE first.
    @Test("every stored field is accounted for — every pane that owns it must carry it")
    func everyStoredFieldIsAccountedFor() {
        let known: Set<String> = [
            "firstChunkCharacters", "asrModel", "ttsEngine", "modelChoice",
            "speechGranularity", "smartTurnEnabled", "smartTurnModelPath",
            "debugMode", "dispatchPolicy", "backgroundPermissionMode",
            "authoringEnabled", "explainBeforeMerge", "explainBeforeImplement",
            "authoringRoute", "authoringModel", "authoringEndpointBaseURL",
            "voiceEndpointModel", "voiceEndpointBaseURL",
            "voiceEndpointEffort", "authoringEndpointEffort",
            "lookupModel", "codexLookupModel", "lookupEffort", "codexSandbox",
            // Never added here when they shipped.
            "streamingChunkSize", "nemotronChunkSize", "ttsPlacement", "asrPlacement",
            "ttsVoice", "voiceModelOverride", "voiceSpeed", "authoringSpeed",
            "workingMemoryEffort", "workingMemoryModel",
            // Owned by General's Advanced pane, which writes the one `.asr` key through `SettingsService.set`;
            // both route rebuilders carry it.
            "echoCanceller",
            // Each claimed by one config (SettingsConfigTests) and carried through route changes.
            "authoringUsesBicycleDefault", "voiceUsesBicycleDefault", "voiceImageModels",
            "backgroundModelRoutingMode", "knowledgeBaseEffort", "nemotronLanguage",
            "noSpeechTimeoutSeconds", "codexLookupEffort", "cursorLookupModel",
            "opencodeLookupEffort", "opencodeLookupModel", "piLookupEffort", "piLookupModel",
        ]
        let actual = Set(Mirror(reflecting: VoiceTuningSettings(firstChunkCharacters: 40))
            .children.compactMap(\.label))

        let added = actual.subtracting(known).sorted()
        let removed = known.subtracting(actual).sorted()
        #expect(added.isEmpty,
                "new field(s) — name them in BOTH SettingsView save() methods, then here: \(added)")
        #expect(removed.isEmpty, "field(s) removed — delete them here too: \(removed)")
    }

    /// This is what the second `save` was doing.
    @Test("rebuilding from stored values without naming a field loses it")
    func rebuildingWithoutNamingAFieldLosesIt() {
        let configured = VoiceTuningSettings(
            firstChunkCharacters: 40,
            modelChoice: .customEndpoint,
            authoringRoute: .customEndpoint,
            authoringModel: "mercury-2.5",
            authoringEndpointBaseURL: "https://api.inceptionlabs.ai",
            voiceEndpointModel: "gemma-4-26b-a4b-it",
            voiceEndpointBaseURL: "https://api.autoloops.ai/v1"
        )

        // What a pane that carries every field produces.
        let carried = VoiceTuningSettings(
            firstChunkCharacters: configured.firstChunkCharacters,
            modelChoice: configured.modelChoice,
            authoringRoute: configured.authoringRoute,
            authoringModel: configured.authoringModel,
            authoringEndpointBaseURL: configured.authoringEndpointBaseURL,
            voiceEndpointModel: configured.voiceEndpointModel,
            voiceEndpointBaseURL: configured.voiceEndpointBaseURL
        )
        #expect(carried.voiceEndpointModel == "gemma-4-26b-a4b-it")
        #expect(carried.resolvedVoiceEndpointBaseURL == "https://api.autoloops.ai/v1")

        // What a pane that forgets them produces — legal Swift, empty result.
        let dropped = VoiceTuningSettings(
            firstChunkCharacters: configured.firstChunkCharacters,
            modelChoice: configured.modelChoice,
            authoringRoute: configured.authoringRoute,
            authoringModel: configured.authoringModel
        )
        #expect(dropped.voiceEndpointModel.isEmpty)
        #expect(dropped.resolvedVoiceEndpointBaseURL.isEmpty)
        #expect(!dropped.isVoiceEndpointConfigured,
                "which is the state Talk failed in, reporting a missing .env credential")
    }
}
