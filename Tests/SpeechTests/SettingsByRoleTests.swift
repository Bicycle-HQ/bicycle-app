import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Work

/// The logic behind the settings window's pages by role: presets, the three permission levels, the dispatch
/// toggle, the unsure band setting and the harness model lists.
@Suite("Settings by role (VOI-203)")
struct SettingsByRoleTests {

    // MARK: - Presets

    /// A fresh install's settings, as the rows the settings database holds.
    private static func fresh(agent extra: [String: String] = [:]) -> SettingsSnapshot {
        SettingsSnapshot(settings: VoiceTuningSettings(firstChunkCharacters: 40), extraAgentRows: extra)
    }

    private static func applying(_ preset: SettingsPreset, to snapshot: SettingsSnapshot) -> SettingsSnapshot {
        snapshot.applying(preset.writes(over: snapshot))
    }

    @Test("each preset, applied to a fresh install, reads back as that preset")
    func presetRoundTrips() {
        for preset in [SettingsPreset.fastest, .balanced, .private] {
            let applied = Self.applying(preset, to: Self.fresh())
            #expect(SettingsPreset.matching(applied) == preset, "\(preset)")
            #expect(PresetControlledSettings(applied) == preset.values, "\(preset)")
        }
    }

    @Test("a preset applied over another preset reads back as the new one")
    func presetOverPreset() {
        let presets = [SettingsPreset.fastest, .balanced, .private]
        for from in presets {
            for to in presets {
                let applied = Self.applying(to, to: Self.applying(from, to: Self.fresh()))
                #expect(SettingsPreset.matching(applied) == to, "\(from) then \(to)")
            }
        }
    }

    @Test("the preset values are the owner's table")
    func presetValues() throws {
        let fastest = try #require(SettingsPreset.fastest.values)
        #expect(fastest.recognition == .bicycleCloud)
        #expect(fastest.voiceEngine == .bicycle)
        #expect(fastest.conversation == .bicycleCloud)
        #expect(fastest.islands == .bicycleCloud)
        #expect(fastest.decisions == .bicycleCloud)
        #expect(fastest.asksBeforeEveryDispatch == false)
        #expect(fastest.unsureBand == .send)
        #expect(fastest.automaticModelSelection == true)

        let balanced = try #require(SettingsPreset.balanced.values)
        #expect(balanced.unsureBand == .answer)
        #expect(PresetControlledSettings(balanced, unsureBand: .send) == fastest)

        let privately = try #require(SettingsPreset.private.values)
        #expect(privately.recognition == .eou)
        #expect(privately.voiceEngine == .pocket)
        #expect(privately.conversation == .ownEndpoint)
        #expect(privately.islands == .ownEndpoint)
        #expect(privately.decisions == .ownEndpoint)
        #expect(privately.asksBeforeEveryDispatch == true)
        #expect(privately.unsureBand == .answer)
        #expect(privately.automaticModelSelection == false)

        #expect(SettingsPreset.custom.values == nil)
    }

    @Test("changing any preset-controlled setting after a preset makes it Custom")
    func changingAControlledSettingIsCustom() {
        let balanced = Self.applying(.balanced, to: Self.fresh())
        let changes: [SettingsRow] = [
            SettingsRow(.asr, "asrModel", ASRModelChoice.eou.rawValue),
            SettingsRow(.tts, "ttsEngine", TTSEngineChoice.system.rawValue),
            SettingsRow(.voiceLLM, "voiceSpeed", SpeedMode.ownSubscription.rawValue),
            SettingsRow(.authoringLLM, "authoringSpeed", SpeedMode.ownSubscription.rawValue),
            SettingsRow(.agent, DecisionRoute.storageKey, DecisionRoute.ownEndpoint.storedValue),
            SettingsRow(.agent, "dispatchPolicy", DispatchPolicy.confirmEverything.rawValue),
            SettingsRow(.agent, "backgroundModelRoutingMode", BackgroundModelRoutingMode.manual.rawValue),
        ]
        for change in changes {
            #expect(SettingsPreset.matching(balanced.applying([change])) == .custom, "\(change)")
        }
    }

    @Test("a setting no preset controls leaves the preset as it was")
    func uncontrolledSettingKeepsThePreset() {
        let fastest = Self.applying(.fastest, to: Self.fresh())
        let changed = fastest.applying([
            SettingsRow(.app, "debugMode", "true"),
            SettingsRow(.tts, "firstChunkCharacters", "90"),
            SettingsRow(.agent, "lookupModel", "claude-opus-5"),
        ])
        #expect(SettingsPreset.matching(changed) == .fastest)
    }

    @Test("a fresh install is Custom: it chooses its background model by hand")
    func freshInstallIsCustom() {
        #expect(SettingsPreset.matching(Self.fresh()) == .custom)
    }

    @Test("Bicycle Cloud over an own endpoint keeps the endpoint and routes through Bicycle Cloud")
    func bicycleOverOwnEndpointKeepsTheEndpoint() {
        let own = Self.fresh().applying([
            SettingsRow(.voiceLLM, "modelChoice", VoiceModelChoice.customEndpoint.rawValue),
            SettingsRow(.voiceLLM, "voiceEndpointBaseURL", "https://example.com/v1"),
            SettingsRow(.authoringLLM, "authoringRoute", AuthoringRoute.customEndpoint.rawValue),
            SettingsRow(.authoringLLM, "authoringEndpointBaseURL", "https://example.com/v1"),
        ])
        let fastest = Self.applying(.fastest, to: own)
        let voice = VoiceLLMConfig(rows: fastest.rows(.voiceLLM))
        #expect(voice.modelChoice == .customEndpoint)
        #expect(voice.voiceUsesBicycleDefault)
        #expect(voice.voiceEndpointBaseURL == "https://example.com/v1")
        let card = AuthoringLLMConfig(rows: fastest.rows(.authoringLLM))
        #expect(card.authoringRoute == .customEndpoint)
        #expect(card.authoringUsesBicycleDefault)
        #expect(ConversationRoute(fastest) == .bicycleCloud)
        #expect(IslandRoute(fastest) == .bicycleCloud)
    }

    @Test("Private over hosted routes moves both lanes to the own endpoint, off Bicycle Cloud")
    func privateMovesToOwnEndpoint() {
        let hosted = Self.fresh().applying([
            SettingsRow(.voiceLLM, "voiceUsesSaralDefault", "true"),
            SettingsRow(.authoringLLM, "authoringUsesSaralDefault", "true"),
        ])
        let applied = Self.applying(.private, to: hosted)
        let voice = VoiceLLMConfig(rows: applied.rows(.voiceLLM))
        #expect(voice.modelChoice == .customEndpoint)
        #expect(!voice.voiceUsesBicycleDefault)
        let card = AuthoringLLMConfig(rows: applied.rows(.authoringLLM))
        #expect(card.authoringRoute == .customEndpoint)
        #expect(!card.authoringUsesBicycleDefault)
        #expect(applied.rows(.agent)[DecisionRoute.storageKey] == "custom")
    }

    @Test("the conversation route reads every stored combination")
    func conversationRouteReadsStorage() {
        func route(_ choice: VoiceModelChoice, _ speed: SpeedMode, bicycleDefault: Bool = false) -> ConversationRoute {
            ConversationRoute(Self.fresh().applying([
                SettingsRow(.voiceLLM, "modelChoice", choice.rawValue),
                SettingsRow(.voiceLLM, "voiceSpeed", speed.rawValue),
                SettingsRow(.voiceLLM, "voiceUsesSaralDefault", bicycleDefault ? "true" : "false"),
            ]))
        }
        #expect(route(.claudeHaiku, .fast) == .bicycleCloud)
        #expect(route(.claudeHaiku, .ownSubscription) == .claudeAccount)
        #expect(route(.gpt56LunaChatGPT, .ownSubscription) == .chatGPTAccount)
        #expect(route(.gpt54MiniChatGPT, .ownSubscription) == .chatGPTAccount)
        #expect(route(.gpt41MiniAPI, .ownSubscription) == .openAIAPIKey)
        #expect(route(.customEndpoint, .fast) == .ownEndpoint)
        #expect(route(.customEndpoint, .fast, bicycleDefault: true) == .bicycleCloud)
        #expect(route(.cursorAgent, .ownSubscription) == .cursorAccount)
    }

    @Test("moving the conversation route to an account drops an override typed for the old one")
    func movingRouteDropsOverride() {
        let claude = Self.fresh().applying([
            SettingsRow(.voiceLLM, "voiceSpeed", SpeedMode.ownSubscription.rawValue),
            SettingsRow(.voiceLLM, "voiceModelOverride", "claude-sonnet-5"),
        ])
        let moved = claude.applying(ConversationRoute.chatGPTAccount.writes(over: claude))
        let voice = VoiceLLMConfig(rows: moved.rows(.voiceLLM))
        #expect(voice.modelChoice.usesChatGPTSubscription)
        #expect(voice.voiceModelOverride.isEmpty)
        #expect(voice.voiceSpeed == .ownSubscription)
    }

    @Test("Private with an empty endpoint URL names each page that needs one")
    func missingEndpoints() {
        let applied = Self.applying(.private, to: Self.fresh())
        #expect(OwnEndpointGaps(applied) == OwnEndpointGaps(conversation: true, islands: true, decisions: true))

        // The conversation lane spends the islands host when it has none of its own.
        let islandsHost = applied.applying([
            SettingsRow(.authoringLLM, "authoringEndpointBaseURL", "https://example.com/v1"),
        ])
        #expect(OwnEndpointGaps(islandsHost) == OwnEndpointGaps(conversation: false, islands: false, decisions: true))

        let all = islandsHost.applying([SettingsRow(.agent, DecisionRoute.endpointKey, "https://example.com/v1")])
        #expect(OwnEndpointGaps(all).isEmpty)

        // Nothing is missing on a route that is not an own endpoint.
        #expect(OwnEndpointGaps(Self.applying(.fastest, to: Self.fresh())).isEmpty)
    }

    // MARK: - Permission levels

    @Test("each level maps to one Claude mode and one Codex sandbox")
    func levelMapping() {
        #expect(PermissionLevel.readOnly.claudeMode == .plan)
        #expect(PermissionLevel.readOnly.codexSandbox == .readOnly)
        #expect(PermissionLevel.editAndRun.claudeMode == .auto)
        #expect(PermissionLevel.editAndRun.codexSandbox == .workspaceWrite)
        #expect(PermissionLevel.anything.claudeMode == .bypass)
        #expect(PermissionLevel.anything.codexSandbox == .dangerFullAccess)
    }

    @Test("an Advanced choice overrides the level for its harness only")
    func advancedOverrides() {
        let permissions = BackgroundPermissions(level: .readOnly, claudeOverride: .inherit, codexOverride: nil)
        #expect(permissions.claudeMode == .inherit)
        #expect(permissions.codexSandbox == .readOnly)

        let codexOnly = BackgroundPermissions(level: .anything, claudeOverride: nil, codexOverride: .inherit)
        #expect(codexOnly.claudeMode == .bypass)
        #expect(codexOnly.codexSandbox == .inherit)
    }

    @Test("the stored rows carry the level, the overrides, and the modes the runners read")
    func permissionRows() {
        let permissions = BackgroundPermissions(level: .editAndRun, claudeOverride: .acceptEdits, codexOverride: nil)
        let rows = permissions.agentRows
        #expect(rows[PermissionLevel.storageKey] == "editAndRun")
        #expect(rows[BackgroundPermissions.claudeOverrideKey] == "acceptEdits")
        #expect(rows[BackgroundPermissions.codexOverrideKey] == BackgroundPermissions.useLevel)
        #expect(rows["backgroundPermissionMode"] == "acceptEdits")
        #expect(rows["codexSandbox"] == "workspaceWrite")
        #expect(BackgroundPermissions(agentRows: rows) == permissions)

        let config = AgentConfig(rows: rows)
        #expect(config.backgroundPermissionMode == .acceptEdits)
        #expect(config.codexSandbox == .workspaceWrite)
    }

    /// Reads rows saved before the levels existed: no `permissionLevel` row.
    private static func legacy(claude: String?, codex: String?) -> BackgroundPermissions {
        var rows: [String: String] = [:]
        rows["backgroundPermissionMode"] = claude
        rows["codexSandbox"] = codex
        return BackgroundPermissions(agentRows: rows)
    }

    @Test("an absent mode follows the level")
    func absentModeFollowsTheLevel() {
        let neither = Self.legacy(claude: nil, codex: nil)
        #expect(neither == BackgroundPermissions(level: .editAndRun, claudeOverride: nil, codexOverride: nil))
        #expect(neither.codexSandbox == .workspaceWrite)

        let claudeOnly = Self.legacy(claude: "plan", codex: nil)
        #expect(claudeOnly == BackgroundPermissions(level: .readOnly, claudeOverride: nil, codexOverride: nil))

        // The level comes from Claude alone; a Codex choice stays Codex's.
        let codexOnly = Self.legacy(claude: nil, codex: "dangerFullAccess")
        #expect(codexOnly == BackgroundPermissions(level: .editAndRun, claudeOverride: nil,
                                                   codexOverride: .dangerFullAccess))
    }

    @Test("a stored default mode follows the level: Claude auto, Codex inherit")
    func storedDefaultFollowsTheLevel() {
        let defaults = Self.legacy(claude: "auto", codex: "inherit")
        #expect(defaults == BackgroundPermissions(level: .editAndRun, claudeOverride: nil, codexOverride: nil))
        #expect(defaults.claudeMode == .auto)
        #expect(defaults.codexSandbox == .workspaceWrite)

        let claudeChosen = Self.legacy(claude: "bypass", codex: "inherit")
        #expect(claudeChosen == BackgroundPermissions(level: .anything, claudeOverride: nil, codexOverride: nil))
        #expect(claudeChosen.codexSandbox == .dangerFullAccess)
    }

    @Test("Claude auto with Codex read only: Edit and run, Codex keeps read only, Claude stays auto")
    func codexChoiceDoesNotMoveClaude() {
        let read = Self.legacy(claude: "auto", codex: "readOnly")
        #expect(read == BackgroundPermissions(level: .editAndRun, claudeOverride: nil, codexOverride: .readOnly))
        #expect(read.claudeMode == .auto)
        #expect(read.codexSandbox == .readOnly)
    }

    @Test("an explicit mode no level produces stays as that harness's override")
    func explicitNonDefaultIsAnOverride() {
        let cases: [(claude: String?, codex: String?, level: PermissionLevel,
                     claudeOverride: BackgroundPermissionMode?, codexOverride: CodexSandboxMode?)] = [
            ("plan", "readOnly", .readOnly, nil, nil),
            ("bypass", "dangerFullAccess", .anything, nil, nil),
            ("auto", "workspaceWrite", .editAndRun, nil, nil),
            ("ask", "readOnly", .editAndRun, .ask, .readOnly),
            ("inherit", "dangerFullAccess", .editAndRun, .inherit, .dangerFullAccess),
            ("acceptEdits", "inherit", .editAndRun, .acceptEdits, nil),
            ("acceptEdits", nil, .editAndRun, .acceptEdits, nil),
            ("plan", "dangerFullAccess", .readOnly, nil, .dangerFullAccess),
        ]
        for item in cases {
            let read = Self.legacy(claude: item.claude, codex: item.codex)
            let label = "\(item.claude ?? "nil")/\(item.codex ?? "nil")"
            #expect(read.level == item.level, "\(label)")
            #expect(read.claudeOverride == item.claudeOverride, "\(label)")
            #expect(read.codexOverride == item.codexOverride, "\(label)")
        }
    }

    @Test("neither harness's mode changes because of the other's stored value")
    func noCrossHarnessChange() {
        let claudeModes: [String?] = [nil] + BackgroundPermissionMode.allCases.map(\.rawValue)
        let codexModes: [String?] = [nil] + CodexSandboxMode.allCases.map(\.rawValue)
        for claude in claudeModes {
            for codex in codexModes {
                let read = Self.legacy(claude: claude, codex: codex)
                let label = "\(claude ?? "nil")/\(codex ?? "nil")"
                // Claude keeps exactly what it ran with; absent was auto.
                #expect(read.claudeMode.rawValue == (claude ?? "auto"), "\(label)")
                // Codex keeps an explicit sandbox; absent or inherit follows the level.
                if let codex, codex != "inherit" {
                    #expect(read.codexSandbox.rawValue == codex, "\(label)")
                } else {
                    #expect(read.codexSandbox == read.level.codexSandbox, "\(label)")
                }
            }
        }
    }

    // MARK: - The launch migration

    @Test("the launch migration writes the level and both modes when no level is stored")
    func migrationWritesOnAbsentLevel() throws {
        let rows = ["backgroundPermissionMode": "auto", "codexSandbox": "readOnly", "lookupModel": "x"]
        let writes = try #require(BackgroundPermissions.migration(agentRows: rows))
        #expect(writes[PermissionLevel.storageKey] == "editAndRun")
        #expect(writes[BackgroundPermissions.claudeOverrideKey] == BackgroundPermissions.useLevel)
        #expect(writes[BackgroundPermissions.codexOverrideKey] == "readOnly")
        #expect(writes["backgroundPermissionMode"] == "auto")
        #expect(writes["codexSandbox"] == "readOnly")
        #expect(writes["lookupModel"] == nil)

        // A fresh install: Codex default inherit moves to the level.
        let fresh = try #require(BackgroundPermissions.migration(agentRows: [:]))
        #expect(fresh["codexSandbox"] == "workspaceWrite")
        #expect(fresh["backgroundPermissionMode"] == "auto")

        // What the page reads after the migration is what the runners read.
        var migrated = rows
        migrated.merge(writes) { _, new in new }
        let page = BackgroundPermissions(agentRows: migrated)
        let runners = AgentConfig(rows: migrated)
        #expect(page.claudeMode == runners.backgroundPermissionMode)
        #expect(page.codexSandbox == runners.codexSandbox)
    }

    @Test("the launch migration does nothing once a level is stored")
    func migrationSkipsAStoredLevel() {
        let rows = [PermissionLevel.storageKey: "readOnly",
                    BackgroundPermissions.claudeOverrideKey: "level",
                    BackgroundPermissions.codexOverrideKey: "level",
                    "backgroundPermissionMode": "plan", "codexSandbox": "readOnly"]
        #expect(BackgroundPermissions.migration(agentRows: rows) == nil)
        // Even a level whose stored modes look like old defaults.
        #expect(BackgroundPermissions.migration(agentRows: [PermissionLevel.storageKey: "anything"]) == nil)
    }

    // MARK: - Ask before every dispatch

    @Test("the dispatch toggle reads the three stored policies and writes two")
    func dispatchToggle() {
        #expect(DispatchPolicy.confirmEverything.asksBeforeEveryDispatch)
        #expect(!DispatchPolicy.confirmWrites.asksBeforeEveryDispatch)
        #expect(!DispatchPolicy.agentDecides.asksBeforeEveryDispatch)
        #expect(DispatchPolicy(asksBeforeEveryDispatch: true) == .confirmEverything)
        #expect(DispatchPolicy(asksBeforeEveryDispatch: false) == .confirmWrites)
    }

    // MARK: - The unsure band

    /// An unsure turn: a do_work turn with needs_work 0.55, planned by `Decide.plan` under each choice.
    private static func unsure(_ choice: UnsureBandChoice, needsWork: Double = 0.55,
                               taskAction: JevAnswers.TaskAction? = nil,
                               kind: JevAnswers.TurnKind = .doWork) -> Decide.TurnPlan {
        let answers = JevAnswers(requestIntelligible: 0.95, turnKind: .init(kind, confidence: 0.9),
                                 openTask: taskAction == nil ? nil : .init("running", confidence: 0.9),
                                 taskAction: taskAction.map { .init($0, confidence: 0.9) },
                                 taskSpecified: 0.9, needsWork: needsWork)
        let board = Decide.BoardState(openTasks: taskAction == nil ? [] : [
            .init(id: UUID(), key: "running", brief: "fix the paste guard")])
        return Decide.plan(.turn(Decide.Turn(id: UUID(), text: "look into the paste guard"), answers,
                                 moment: .final, previous: nil),
                           board, Decide.Thresholds(.shipped, unsureBand: choice), channels: .shipped)
    }

    private static func dispatches(_ plan: Decide.TurnPlan) -> Bool {
        plan.actions.contains { if case .dispatch = $0 { true } else { false } }
    }

    @Test("the unsure band defaults to answering, including for the removed ask value")
    func unsureBandDefault() {
        #expect(UnsureBandChoice(stored: nil) == .answer)
        #expect(UnsureBandChoice(stored: "") == .answer)
        #expect(UnsureBandChoice(stored: "ask") == .answer)
        #expect(UnsureBandChoice(stored: "send") == .send)
        #expect(UnsureBandChoice(stored: "answer") == .answer)
    }

    @Test("Answer without one turns an unsure turn into an ordinary answer")
    func unsureBandAnswer() {
        let plan = Self.unsure(.answer)
        #expect(plan.offer == nil)
        #expect(!Self.dispatches(plan))
        #expect(plan.intent == .answer)
    }

    @Test("Send an agent dispatches an unsure turn as if the router were sure")
    func unsureBandSend() {
        #expect(Self.dispatches(Self.unsure(.send)))
    }

    @Test("a respond turn in the band is answered under every choice")
    func unsureBandSkipsRespondTurns() {
        for choice in UnsureBandChoice.allCases {
            let plan = Self.unsure(choice, kind: .respond)
            #expect(plan.offer == nil, "\(choice)")
            #expect(!Self.dispatches(plan), "\(choice)")
        }
    }

    @Test("a turn outside the unsure band is the same under every choice")
    func unsureBandLeavesOtherTurns() {
        for choice in UnsureBandChoice.allCases {
            #expect(Self.unsure(choice, needsWork: 0.1) == Self.unsure(.answer, needsWork: 0.1), "\(choice)")
        }
    }

    // MARK: - Harness model lists

    @Test("opencode models: one provider/model id per line")
    func parsesOpenCode() {
        let output = """
            opencode/big-pickle
            openai/gpt-5.6-terra
            \u{1B}[0manthropic/claude-sonnet-5\u{1B}[0m

            openai/gpt-5.6-terra
            """
        #expect(HarnessModelListing.opencode.parse(output)
                == ["opencode/big-pickle", "openai/gpt-5.6-terra", "anthropic/claude-sonnet-5"])
    }

    @Test("pi --list-models: a table whose first two columns are provider and model")
    func parsesPi() {
        let output = """
            provider      model                context  max-out  thinking  images
            openai-codex  gpt-5.3-codex-spark  128K     128K     yes       no
            openai-codex  gpt-5.6-terra        272K     128K     yes       yes
            anthropic     claude-sonnet-5      200K     64K      yes       yes
            """
        #expect(HarnessModelListing.pi.parse(output)
                == ["openai-codex/gpt-5.3-codex-spark", "openai-codex/gpt-5.6-terra", "anthropic/claude-sonnet-5"])
    }

    @Test("output that is not a model list parses to nothing")
    func parsesGarbageToNothing() {
        #expect(HarnessModelListing.opencode.parse("").isEmpty)
        #expect(HarnessModelListing.opencode.parse("Error: not logged in to any provider").isEmpty)
        #expect(HarnessModelListing.pi.parse("No models available. Run pi login.").isEmpty)
        #expect(HarnessModelListing.pi.parse("provider  model  context").isEmpty)
    }

    @Test("a listing that fails says why in one line")
    func failuresSayWhy() {
        let pi = HarnessModelListing.pi
        #expect(pi.interpret(.notInstalled) == .unavailable("Couldn't list Pi models: pi isn't installed."))
        #expect(pi.interpret(.timedOut) == .unavailable("Couldn't list Pi models: pi didn't answer in time."))
        #expect(pi.interpret(.exited(status: 1, output: "boom"))
                == .unavailable("Couldn't list Pi models: pi --list-models exited with status 1."))
        #expect(pi.interpret(.exited(status: 0, output: "No models available."))
                == .unavailable("Couldn't list Pi models: pi --list-models listed none."))
        let opencode = HarnessModelListing.opencode
        #expect(opencode.interpret(.exited(status: 0, output: "openai/gpt-5.6-terra\n"))
                == .models(["openai/gpt-5.6-terra"]))
        #expect(opencode.interpret(.notInstalled)
                == .unavailable("Couldn't list OpenCode models: opencode isn't installed."))
    }
}
