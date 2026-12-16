import Base
import Runtime
import KnowledgeBase
import Perceive
import Stage
import AppKit
import SwiftUI

/// Groups follow a spoken turn: Listening, Thinking, Speaking, then the shortcut. `ConversationRoute` maps the route picker to its three stored keys.
struct ConversationSettingsView: View {
    let manager: SpeechModelManager
    let onTTSVoiceChanged: () -> Void

    @Environment(AppModel.self) private var model

    @State private var asrModel: ASRModelChoice
    @State private var smartTurnEnabled: Bool
    @State private var noSpeechTimeoutSeconds: Int
    @State private var drawingWaitSeconds = AppSettings.drawingWaitSeconds
    @State private var teachingDepth = AppSettings.teachingDepth
    @State private var echoCanceller: EchoCancellerChoice
    @State private var microphoneRecording = AppSettings.microphoneRecordingEnabled
    /// Bumped on each general-keyword edit so the board list below recomputes.
    @State private var generalKeywordsRevision = 0
    @State private var streamingChunkSize: StreamingChunkSizeChoice
    @State private var nemotronChunkSize: NemotronChunkSizeChoice
    @State private var nemotronLanguage: NemotronLanguageChoice
    @State private var asrPlacement: ASRPlacementChoice

    @State private var modelChoice: VoiceModelChoice
    @State private var voiceEndpointModel: String
    @State private var voiceModelOverride: String
    @State private var voiceEndpointBaseURL: String
    @State private var voiceEndpointEffort: EndpointReasoningEffort
    @State private var voiceSpeed: SpeedMode
    @State private var voiceUsesBicycleDefault: Bool
    @State private var voiceImageModels: String
    /// Read only: an empty conversation host uses the islands host.
    @State private var authoringEndpointBaseURL: String
    /// Cleared the moment it reaches the Keychain.
    @State private var voiceKeyDraft = ""
    @State private var voiceKeyStored = EndpointKey(lane: .voice).isStored
    @State private var voiceKeyError: String?
    @State private var chatGPTConnected: Bool?
    @State private var authRevision = 0
    @State private var fastModeProbe = FastModeProbe()

    @State private var ttsEngine: TTSEngineChoice
    @State private var ttsVoice: String
    @State private var firstChunkCharacters: Double
    @State private var speechGranularity: SpeechGranularity
    @State private var ttsPlacement: TTSPlacementChoice
    @State private var audition = VoiceSampleAudition(folder: "pocket")
    @State private var bicycleAudition = VoiceSampleAudition(folder: "")
    @State private var bicycleVoices = BicycleCloudVoice.offered
    @State private var pocketTTSCache = PocketTTSCache.inspection()

    private static let allowedRange: ClosedRange<Double> = {
        let bounds = VoiceTuningSettings.allowedFirstChunk
        return Double(bounds.lowerBound)...Double(bounds.upperBound)
    }()

    private static let noSpeechTimeoutChoices = [15, 30, 60, 120, 300]
    private static let drawingWaitChoices = [5, 10, 15, 20, 30, 45, 60]

    init(manager: SpeechModelManager, onTTSVoiceChanged: @escaping () -> Void) {
        self.manager = manager
        self.onTTSVoiceChanged = onTTSVoiceChanged
        let loaded = AppSettings.current
        _asrModel = State(initialValue: loaded.asrModel)
        _smartTurnEnabled = State(initialValue: loaded.smartTurnEnabled)
        _noSpeechTimeoutSeconds = State(initialValue: loaded.noSpeechTimeoutSeconds)
        _echoCanceller = State(initialValue: loaded.echoCanceller)
        _streamingChunkSize = State(initialValue: loaded.streamingChunkSize)
        _nemotronChunkSize = State(initialValue: loaded.nemotronChunkSize)
        _nemotronLanguage = State(initialValue: loaded.nemotronLanguage)
        _asrPlacement = State(initialValue: loaded.asrPlacement)
        _modelChoice = State(initialValue: loaded.modelChoice)
        _voiceEndpointModel = State(initialValue: loaded.voiceEndpointModel)
        _voiceModelOverride = State(initialValue: loaded.voiceModelOverride)
        _voiceEndpointBaseURL = State(initialValue: loaded.voiceEndpointBaseURL)
        _voiceEndpointEffort = State(initialValue: loaded.voiceEndpointEffort)
        _voiceSpeed = State(initialValue: loaded.voiceSpeed)
        _voiceUsesBicycleDefault = State(initialValue: loaded.voiceUsesBicycleDefault)
        _voiceImageModels = State(initialValue: loaded.voiceImageModels)
        _authoringEndpointBaseURL = State(initialValue: loaded.authoringEndpointBaseURL)
        _ttsEngine = State(initialValue: loaded.ttsEngine)
        _ttsVoice = State(initialValue: loaded.ttsVoice)
        _firstChunkCharacters = State(initialValue: Double(loaded.firstChunkCharacters))
        _speechGranularity = State(initialValue: loaded.speechGranularity)
        _ttsPlacement = State(initialValue: loaded.ttsPlacement)
    }

    var body: some View {
        SettingsPageScroll(page: .conversation) {
            listeningSection
            thinkingSection
            speakingSection
            SettingsSection(title: "Keyboard") {
                SettingItem(label: "Call hotkey", anchor: "hotkeyEnabled") {
                    Toggle("Start and stop calls from any app", isOn: Bindable(model.hotkey).isEnabled)
                    Consequence("Press the key once to start a call on the selected board. Press it again to stop.")
                }
                SettingItem(label: "Hotkey", anchor: "hotkeyKey") {
                    Picker("Hotkey", selection: Bindable(model.hotkey).key) {
                        ForEach(GlobalHotkey.Key.allCases, id: \.self) { key in
                            Text(key == .option ? "Option (⌥)" : "Control (⌃)").tag(key)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    .disabled(!model.hotkey.isEnabled)
                    Consequence("Either side works. Use the key on its own; your other keyboard shortcuts keep working.")
                }
                // Its Accessibility warning and System Settings button are behaviour.
                HotkeyHintBar()
            }
            .id("keyboard")
        }
        .onAppear { manager.refreshStates() }
        .task { chatGPTConnected = await ChatGPTVoiceAccount.shared.isConnected() }
        .task { await fastModeProbe.probeIfNeeded() }
        .task(id: ttsEngine) { await observePocketTTSCache() }
        .onDisappear {
            audition.stop()
            bicycleAudition.stop()
        }
    }

    // MARK: - Listening

    /// Wispr Flow outsources recognition and leaves Bicycle's recogniser fed silence.
    private enum RecognitionPick: Hashable {
        case asr(ASRModelChoice)
        case wisprFlow
    }

    private var recognitionChoices: [ASRModelChoice] {
        let offered: [ASRModelChoice] = [.bicycleCloud, .eou, .nemotron]
        return offered.contains(asrModel) ? offered : offered + [asrModel]
    }

    @ViewBuilder
    private var listeningSection: some View {
        SettingsSection(title: "Listening") {
            SettingItem(label: "Recognition", anchor: "recognition") {
                let shownASR = BicycleAccount.shared.pendingParts.contains(.listening) ? .bicycleCloud : asrModel
                let shown: RecognitionPick = model.wisprMode.isEnabled ? .wisprFlow : .asr(shownASR)
                HStack(spacing: Space.md) {
                    Picker("Recognition", selection: Binding(get: { shown }, set: { pick in
                        switch pick {
                        case .wisprFlow:
                            model.wisprMode.isEnabled = true
                        case let .asr(choice):
                            model.wisprMode.isEnabled = false
                            BicycleAccount.shared.requireSignIn(.listening(from: asrModel), when: choice == .bicycleCloud) {
                                chooseRecognition(choice)
                            }
                        }
                    })) {
                        ForEach(recognitionChoices, id: \.self) { choice in
                            Text(choice.settingsLabel).tag(RecognitionPick.asr(choice))
                        }
                        Text("Wispr Flow").tag(RecognitionPick.wisprFlow)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    BicycleMoveStatus(.listening)
                }

                if model.wisprMode.isEnabled {
                    Consequence("Wispr Flow hears you. Click the board, hold Wispr's key and speak: "
                                + "Bicycle stops talking, takes Wispr's words as your turn, and starts Talk "
                                + "if it is off. Bicycle's own listening stays off.")
                } else {
                    Consequence(asrModel.settingsConsequence)
                    if let selected = manager.selectedModel {
                        RecognitionDownloadStatus(model: selected, manager: manager)
                    }
                }
            }

            if model.wisprMode.isEnabled {
                SettingItem(label: "Wispr key", anchor: "wisprModeKey") {
                    Picker("Wispr key", selection: Bindable(model.wisprMode).key) {
                        ForEach(WisprMode.Key.allCases, id: \.self) { key in
                            Text(key.label).tag(key)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Consequence("Set this to the key Wispr Flow listens on. Pressing it cuts what Bicycle "
                                + "is saying; this needs Accessibility permission.")
                }
            }

            SettingItem(label: "Keywords", anchor: "keywords") {
                KeywordsField(keywords: AppSettings.recognitionKeywords) { keywords in
                    AppSettings.setRecognitionKeywords(keywords)
                    generalKeywordsRevision += 1
                }
                Consequence("Words Bicycle should listen for on every board, like names and product "
                            + "terms. One per line. Each board adds its own keywords and terms from its "
                            + "files, listed below. Takes effect on your next conversation.")
                BoardRecognitionTermsList(model: model, asrModel: asrModel,
                                          generalRevision: generalKeywordsRevision)
            }

            SettingItem(label: "Decide when I've finished speaking", anchor: "smartTurn") {
                Toggle("Wait for a natural end of sentence", isOn: $smartTurnEnabled)
                    .onChange(of: smartTurnEnabled) { _, _ in saveSmartTurn() }
                Consequence("Without it, a turn ends after a flat 900 ms of silence, so a pause "
                            + "mid-sentence cuts it in half. With it, a finished sentence ends about "
                            + "625 ms sooner. It runs on the CPU at roughly 42 ms per decision.")
                if smartTurnEnabled, BundledSmartTurnModel.url() == nil {
                    Label("The turn model that ships with Bicycle is missing. Rebuild the app package.",
                          systemImage: "exclamationmark.triangle")
                        .font(Typography.label)
                        .foregroundStyle(Palette.warning)
                }
            }

            SettingItem(label: "Stop listening after no speech", anchor: "noSpeech") {
                Picker("Stop listening after no speech", selection: $noSpeechTimeoutSeconds) {
                    ForEach(Self.noSpeechTimeoutChoices, id: \.self) { seconds in
                        Text(Self.noSpeechTimeoutLabel(seconds)).tag(seconds)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 200)
                .onChange(of: noSpeechTimeoutSeconds) { _, _ in saveNoSpeechTimeout() }
                Consequence("Ends the conversation when neither you nor Bicycle has spoken for this long. "
                            + "The clock starts again from zero each time Bicycle stops speaking, so long "
                            + "replies and walks never end it.")
            }

            SettingItem(label: "Wait after drawing before replying", anchor: "drawingWait") {
                Picker("Wait after drawing before replying", selection: $drawingWaitSeconds) {
                    ForEach(Self.drawingWaitChoices, id: \.self) { seconds in
                        Text("\(seconds) seconds").tag(seconds)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: 200)
                .onChange(of: drawingWaitSeconds) { _, seconds in AppSettings.setDrawingWaitSeconds(seconds) }
                Consequence("While you draw on the whiteboard, Bicycle stays quiet. It replies once, about "
                            + "the drawing, after this long with no edit and no speech from you. A question "
                            + "you ask Bicycle while drawing is answered at once.")
            }

            SettingItem(label: "Microphone processing", anchor: "microphone") {
                Picker("Microphone processing", selection: Binding(
                    get: { echoCanceller.offeredInSettings },
                    set: { echoCanceller = $0 })) {
                    ForEach(EchoCancellerChoice.settingsChoices, id: \.self) { choice in
                        Text(choice.settingsLabel).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: echoCanceller) { _, _ in
                    try? AppSettings.shared.set(.asr, "echoCanceller", echoCanceller.rawValue)
                }
                Consequence(echoCanceller.offeredInSettings.settingsConsequence)
                Consequence("Takes effect on your next conversation.")
            }

            if echoCanceller.offeredInSettings == .appleVoxLock {
                VoiceSampleSetting(voice: model.voice)
            }

            // Dev mode only: with it off, Canvas runs on shipped defaults and saves no recordings.
            if DevMode.shared.isOn {
                SettingItem(label: "Save microphone recordings", anchor: "microphoneRecording") {
                    Toggle("Save microphone recordings", isOn: $microphoneRecording)
                        .onChange(of: microphoneRecording) { _, enabled in
                            AppSettings.setMicrophoneRecordingEnabled(enabled)
                        }
                    Consequence("Each conversation saves what the microphone heard, before and after echo "
                                + "and noise removal, to ~/.canvas-mac/audio-recordings. Turn off when done; "
                                + "files are not deleted automatically. Takes effect on your next conversation.")
                    Button("Show recordings") {
                        let folder = MicrophoneRecorder.folder
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(folder)
                    }
                }
            }

            SettingsAdvanced(anchor: "listening.advanced") { listeningAdvanced }
        }
        .id("listening")
    }

    /// Each model has its own chunk variants and downloads, so a shared control would create invalid model paths.
    @ViewBuilder
    private var listeningAdvanced: some View {
        switch asrModel {
        case .eou:
            SettingItem(label: "Recognition runs on") { asrPlacementPicker }
            SettingItem(label: "Streaming chunk size") {
                Picker("Streaming chunk size", selection: $streamingChunkSize) {
                    ForEach(StreamingChunkSizeChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: streamingChunkSize) { _, _ in saveASRAdvanced() }
                Consequence(streamingChunkSize.consequence)
            }
        case .nemotron:
            SettingItem(label: "Recognition runs on") { asrPlacementPicker }
            SettingItem(label: "Language") {
                Picker("Language", selection: $nemotronLanguage) {
                    ForEach(NemotronLanguageChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 200)
                .onChange(of: nemotronLanguage) { _, _ in saveASRAdvanced() }
                Consequence(nemotronLanguage == .automatic
                            ? "Detects the language for each turn. Use this for mixed-language speech."
                            : "Locks recognition to \(nemotronLanguage.displayName), keeping its script "
                                + "and recognising command names better.")
                Consequence("Changing it downloads the matching vocabulary.")
            }
            SettingItem(label: "Chunk size") {
                Picker("Chunk size", selection: $nemotronChunkSize) {
                    ForEach(NemotronChunkSizeChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: nemotronChunkSize) { _, _ in saveASRAdvanced() }
                Consequence(nemotronChunkSize.consequence + " Each size is a separate download.")
            }
        case .bicycleCloud, .parakeet:
            Consequence("Placement and chunk size apply to the streaming recognition on this Mac. "
                        + "Choose one above and its settings appear here.")
        }
    }

    private var asrPlacementPicker: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Picker("Recognition runs on", selection: $asrPlacement) {
                ForEach(ASRPlacementChoice.allCases, id: \.self) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: asrPlacement) { _, _ in saveASRAdvanced() }
            Consequence(asrPlacement.consequence)
        }
    }

    private static func noSpeechTimeoutLabel(_ seconds: Int) -> String {
        switch seconds {
        case 60: "1 minute"
        case 120: "2 minutes"
        case 300: "5 minutes"
        default: "\(seconds) seconds"
        }
    }

    private func chooseRecognition(_ choice: ASRModelChoice) {
        switch choice {
        case .bicycleCloud:
            manager.selectBicycleCloud()
        case .eou:
            selectOnDevice(SpeechModelCatalog.streamingEou)
        case .nemotron:
            selectOnDevice(SpeechModelCatalog.streamingNemotron)
        case .parakeet:
            // Offered only while current; batch models are chosen on the Developer page.
            return
        }
        manager.refreshStates()
        asrModel = AppSettings.current.asrModel
    }

    private func selectOnDevice(_ speechModel: SpeechModel) {
        manager.select(speechModel)
        switch manager.state(for: speechModel) {
        case .notInstalled, .failed:
            if !manager.isInstalling { manager.install(speechModel) }
        case .installing, .installed, .usingCustomFolder:
            break
        }
    }

    // MARK: - Thinking

    private var route: ConversationRoute {
        _ = authRevision
        return ConversationRoute(AppSettings.snapshot.applying([
            SettingsRow(.voiceLLM, "modelChoice", modelChoice.rawValue),
            SettingsRow(.voiceLLM, "voiceSpeed", voiceSpeed.rawValue),
            SettingsRow(.voiceLLM, "voiceUsesSaralDefault", voiceUsesBicycleDefault ? "true" : "false"),
        ]))
    }

    @ViewBuilder
    private var thinkingSection: some View {
        SettingsSection(title: "Thinking") {
            SettingItem(label: "Teaching depth", anchor: "teaching-depth") {
                Picker("Teaching depth", selection: $teachingDepth) {
                    Text("Quick").tag("quick")
                    Text("Standard").tag("standard")
                    Text("Deep").tag("deep")
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
                .onChange(of: teachingDepth) { _, depth in AppSettings.setTeachingDepth(depth) }
                Consequence("Every answer starts with a tiny example and walks it. "
                            + "Depth decides how much theory follows. The same setting as Bicycle on the web.")
            }

            SettingItem(label: "Runs on", anchor: "thinking") {
                let shown = BicycleAccount.shared.pendingParts.contains(.conversation) ? .bicycleCloud : route
                HStack(spacing: Space.md) {
                    Picker("Runs on", selection: Binding(get: { shown }, set: { choice in
                        BicycleAccount.shared.requireSignIn(.conversation(from: route), when: choice == .bicycleCloud) {
                            chooseRoute(choice)
                        }
                    })) {
                        ForEach(ConversationRoute.allCases, id: \.self) { choice in
                            Text(choice.displayName).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    BicycleMoveStatus(.conversation)
                }

                Consequence(route.consequence)
                if route != .bicycleCloud { RouteAuthStatus(state: voiceAuth) }
            }

            switch route {
            case .bicycleCloud:
                LaneSpeedControl(
                    lane: .voice,
                    speed: bicycleSpeedBinding,
                    resolution: voiceResolution,
                    status: fastModeStatus,
                    allowance: FastModeAllowance(lane: .voice, tokensUsed: 0),
                    onChange: {}
                )
            case .claudeAccount, .chatGPTAccount, .openAIAPIKey, .cursorAccount:
                SettingItem(label: "Model") {
                    ModelIDPicker(
                        options: ModelCatalog.voiceOptions(for: modelChoice),
                        value: voiceModelBinding,
                        placeholder: "Model id",
                        onChange: saveVoiceLLM
                    )
                }
            case .ownEndpoint:
                voiceEndpointFields
            }

            if route == .bicycleCloud { bicycleImagesItem } else { voiceImagesItem }
        }
    }

    /// Read-only: the person cannot know which model Bicycle runs.
    @ViewBuilder
    private var bicycleImagesItem: some View {
        SettingItem(label: "Images") {
            Consequence(fastModeProbe.voiceImages != false
                        ? "Bicycle Cloud's model sees pasted images."
                        : "Bicycle Cloud's model can't see images. The voice is told the file path; "
                          + "the board's agent opens it.")
        }
    }

    private var selectedVoiceModelID: String {
        route == .ownEndpoint
            ? voiceEndpointModel.trimmingCharacters(in: .whitespacesAndNewlines)
            : voiceModelBinding.wrappedValue
    }

    /// Stored per model id.
    @ViewBuilder
    private var voiceImagesItem: some View {
        SettingItem(label: "Images") {
            Toggle("This model can see images", isOn: Binding(
                get: { VoiceImageModels.contains(voiceImageModels, model: selectedVoiceModelID) },
                set: { on in
                    voiceImageModels = VoiceImageModels.setting(
                        voiceImageModels, model: selectedVoiceModelID, seesImages: on)
                    saveVoiceLLM()
                }
            ))
            .disabled(selectedVoiceModelID.isEmpty)
            Consequence(VoiceImageModels.contains(voiceImageModels, model: selectedVoiceModelID)
                        ? "Pasted and dropped images are shrunk to \(VoiceImage.maxEdge) px and sent "
                          + "to the voice model with your turn. Applies from the next conversation."
                        : "The voice model is told an image's file path; the board's agent opens it.")
        }
    }

    private func chooseRoute(_ new: ConversationRoute) {
        guard new != route else { return }
        AppSettings.write(new.writes(over: AppSettings.snapshot))
        let loaded = AppSettings.current
        modelChoice = loaded.modelChoice
        voiceModelOverride = loaded.voiceModelOverride
        voiceSpeed = loaded.voiceSpeed
        voiceUsesBicycleDefault = loaded.voiceUsesBicycleDefault
        voiceImageModels = loaded.voiceImageModels
        authRevision += 1
    }

    /// Choosing your own subscription leaves Bicycle Cloud for the route underneath.
    private var bicycleSpeedBinding: Binding<SpeedMode> {
        Binding(
            get: { .fast },
            set: { speed in
                guard speed == .ownSubscription else { return }
                switch modelChoice {
                case .customEndpoint: chooseRoute(.ownEndpoint)
                case .claudeHaiku: chooseRoute(.claudeAccount)
                case .gpt54MiniChatGPT, .gpt56LunaChatGPT: chooseRoute(.chatGPTAccount)
                case .gpt41MiniAPI: chooseRoute(.openAIAPIKey)
                case .cursorAgent: chooseRoute(.cursorAccount)
                }
            }
        )
    }

    /// Empty means the route's own pin.
    private var voiceModelBinding: Binding<String> {
        Binding(
            get: {
                let baseline: String
                if modelChoice == .cursorAgent {
                    baseline = AppSettings.current.cursorLookupModel
                } else {
                    baseline = modelChoice.modelID
                }
                return voiceModelOverride.isEmpty ? baseline : voiceModelOverride
            },
            set: { picked in
                let baseline = modelChoice == .cursorAgent
                    ? AppSettings.current.cursorLookupModel
                    : modelChoice.modelID
                voiceModelOverride = picked == baseline ? "" : picked
            }
        )
    }

    private var voiceSharesAuthoringHost: Bool {
        let trimmed = voiceEndpointBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == authoringEndpointBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var voiceAuth: RouteAuthState {
        _ = authRevision
        let base = voiceSharesAuthoringHost ? authoringEndpointBaseURL : voiceEndpointBaseURL
        return RouteAuth.voice(modelChoice, chatGPTConnected: chatGPTConnected,
                               sharesCardHost: voiceSharesAuthoringHost, endpointBaseURL: base)
    }

    private var fastModeStatus: FastModeStatus {
        FastModeStatus(keySaved: true, hostReachable: fastModeProbe.reachable,
                       remaining: FastModeAllowance(lane: .voice, tokensUsed: 0).remaining)
    }

    private var voiceResolution: LaneResolution {
        _ = authRevision
        let hosted: Bool
        if case .satisfied = RouteAuth.voice(modelChoice == .customEndpoint ? .claudeHaiku : modelChoice,
                                             chatGPTConnected: chatGPTConnected,
                                             sharesCardHost: voiceSharesAuthoringHost) {
            hosted = true
        } else {
            hosted = false
        }
        return LanePrecedence.resolve(LaneInputs(speed: .fast, customEndpointConfigured: false,
                                                 fastMode: fastModeStatus, hostedRouteConfigured: hosted))
    }

    /// Left empty, the host and key come from the islands endpoint.
    @ViewBuilder
    private var voiceEndpointFields: some View {
        SettingItem(label: "Base URL") {
            TextField("Leave empty to use the islands endpoint", text: $voiceEndpointBaseURL)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveVoiceLLM() }
                .onChange(of: voiceEndpointBaseURL) { _, _ in saveVoiceLLM() }
            Consequence("https, or http for localhost. Give it with or without the /v1/chat/completions path; "
                        + "Bicycle adds what is missing.")
            // As prominent as the URL field: the failure looks like success.
            Label(AuthoringRoute.toolCallingWarning, systemImage: "exclamationmark.triangle.fill")
                .font(Typography.body)
                .foregroundStyle(Palette.warning)
                .fixedSize(horizontal: false, vertical: true)
        }

        SettingItem(label: "API key") {
            if voiceSharesAuthoringHost {
                Consequence("Uses the islands endpoint's host and key.")
            } else {
                HStack(spacing: Space.md) {
                    SecureField(voiceKeyStored ? "Replace the saved key" : "Paste this host's key",
                                text: $voiceKeyDraft)
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .onSubmit { saveVoiceKey() }
                    Button("Save", action: saveVoiceKey)
                        .disabled(voiceKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let voiceKeyError {
                    Consequence(voiceKeyError, warns: true)
                } else {
                    Consequence(voiceKeyStored
                                ? "A separate key is saved for this host."
                                : CustomEndpoint.isLocal(base: voiceEndpointBaseURL)
                                ? "Runs on this Mac, so no key is needed."
                                : "No key saved for this host. Talk will not start until there is one.")
                }
            }
        }

        SettingItem(label: "Model id") {
            // A text box: Canvas cannot know what a self-hosted model calls itself.
            TextField("Whatever your host calls it", text: $voiceEndpointModel)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .onSubmit { saveVoiceLLM() }
                .onChange(of: voiceEndpointModel) { _, _ in saveVoiceLLM() }
        }

        SettingItem(label: "Reasoning") {
            Picker("Reasoning", selection: $voiceEndpointEffort) {
                ForEach(EndpointReasoningEffort.allCases, id: \.self) { effort in
                    Text(effort.displayName).tag(effort)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(maxWidth: 280)
            .onChange(of: voiceEndpointEffort) { _, _ in saveVoiceLLM() }
            Consequence("Lower effort can make replies start sooner. Endpoints that do not support "
                        + "this field may refuse the request, so use Endpoint default unless yours "
                        + "documents a reasoning setting.")
        }
    }

    private func saveVoiceKey() {
        do {
            try EndpointKey(lane: .voice).save(voiceKeyDraft)
            voiceKeyDraft = ""
            voiceKeyStored = true
            voiceKeyError = nil
            authRevision += 1
        } catch {
            voiceKeyError = error.localizedDescription
        }
    }

    // MARK: - Speaking

    @ViewBuilder
    private var speakingSection: some View {
        SettingsSection(title: "Speaking") {
            SettingItem(label: "Voice engine", anchor: "voiceEngine") {
                let shown = BicycleAccount.shared.pendingParts.contains(.voice) ? .bicycle : ttsEngine
                HStack(spacing: Space.md) {
                    Picker("Voice engine", selection: Binding(get: { shown }, set: { choice in
                        BicycleAccount.shared.requireSignIn(.voice(from: ttsEngine), when: choice == .bicycle) {
                            ttsEngine = choice
                        }
                    })) {
                        ForEach([TTSEngineChoice.bicycle, .pocket, .system], id: \.self) { choice in
                            Text(choice.settingsLabel).tag(choice)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: 280)
                    BicycleMoveStatus(.voice)
                }
                .onChange(of: ttsEngine) { _, _ in chooseTTSEngine() }
                Consequence(ttsEngine.settingsConsequence)
            }

            switch ttsEngine {
            case .bicycle: bicycleVoicePicker
            case .pocket:
                pocketTTSDownloadStatus
                pocketVoicePicker
            case .system: EmptyView()
            }

            SettingsAdvanced(anchor: "speaking.advanced") { speakingAdvanced }
        }
    }

    /// List comes from `/v1/audio/voices` (last fetched offline); a voice with no recording has no play button.
    @ViewBuilder
    private var bicycleVoicePicker: some View {
        SettingItem(label: "Voice", anchor: "voice") {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(bicycleVoices) { voice in
                        VoiceRow(
                            name: voice.displayName,
                            isSelected: ttsVoice == voice.id,
                            isSpeaking: bicycleAudition.state == .speaking(voice.id),
                            onChoose: {
                                ttsVoice = voice.id
                                saveTTSVoice()
                            },
                            onPlay: bicycleAudition.sample(for: voice.id) == nil
                                ? nil : { bicycleAudition.play(voice: voice.id) },
                            onStop: { bicycleAudition.stop() }
                        )
                        if voice.id != bicycleVoices.last?.id { Divider() }
                    }
                }
            }
            .frame(height: 240)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.07)))

            if case let .failed(message) = bicycleAudition.state {
                Consequence(message, warns: true)
            } else {
                Consequence("Each sample speaks the same line, so only the voice changes between them.")
            }
        }
        .task { bicycleVoices = await BicycleVoiceCatalogue.refresh() }
    }

    /// A voice name predicts nothing; choosing between 26 unheard is a lottery.
    @ViewBuilder
    private var pocketVoicePicker: some View {
        SettingItem(label: "Voice", anchor: "voice") {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(PocketTTSVoice.all) { voice in
                        VoiceRow(
                            voice: voice,
                            isSelected: ttsVoice == voice.id,
                            isSpeaking: audition.state == .speaking(voice.id),
                            onChoose: {
                                ttsVoice = voice.id
                                saveTTSVoice()
                            },
                            onPlay: audition.sample(for: voice.id) == nil
                                ? nil : { audition.play(voice: voice.id) },
                            onStop: { audition.stop() }
                        )
                        if voice.id != PocketTTSVoice.all.last?.id { Divider() }
                    }
                }
            }
            .frame(height: 200)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.07)))

            if case let .failed(message) = audition.state {
                Consequence(message, warns: true)
            } else {
                Consequence("Each sample speaks the same line, so only the voice changes between them.")
            }
        }
    }

    @ViewBuilder
    private var pocketTTSDownloadStatus: some View {
        if pocketTTSCache.isComplete {
            Consequence("The natural voice (Pocket TTS) is on this Mac (\(pocketTTSCache.sizeDescription)).")
        } else {
            HStack(spacing: Space.sm) {
                ProgressView().controlSize(.small)
                Text("Downloading the natural voice (Pocket TTS)… \(pocketTTSCache.sizeDescription) received")
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
            }
            Consequence("Bicycle keeps using the instant voice until the download finishes.")
        }
    }

    @MainActor
    private func observePocketTTSCache() async {
        guard ttsEngine == .pocket else { return }
        repeat {
            pocketTTSCache = PocketTTSCache.inspection()
            guard !pocketTTSCache.isComplete else { return }
            try? await Task.sleep(for: .seconds(1))
        } while !Task.isCancelled
    }

    @ViewBuilder
    private var speakingAdvanced: some View {
        SettingItem(label: "Start speaking after \(Int(firstChunkCharacters)) characters") {
            Slider(value: $firstChunkCharacters, in: Self.allowedRange, step: 1)
                .onChange(of: firstChunkCharacters) { _, _ in saveTTSAdvanced() }
            Consequence("Lower is faster but can sound clipped. The rest of the reply follows at "
                        + "sentence boundaries.")
        }

        SettingItem(label: "Speech chunking") {
            Picker("Speech chunking", selection: $speechGranularity) {
                ForEach(SpeechGranularity.allCases, id: \.self) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .onChange(of: speechGranularity) { _, _ in saveTTSAdvanced() }
            Consequence(speechGranularity.consequence,
                        warns: ttsEngine == .pocket && (speechGranularity == .token || speechGranularity == .word))
        }

        if ttsEngine == .pocket {
            SettingItem(label: "Speech runs on") {
                Picker("Speech runs on", selection: $ttsPlacement) {
                    ForEach(TTSPlacementChoice.allCases, id: \.self) { choice in
                        Text(choice.displayName).tag(choice)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .onChange(of: ttsPlacement) { _, _ in saveTTSAdvanced() }
                Consequence(ttsPlacement.consequence)
            }
        }
    }

    /// Changed with the engine so a natural-voice pack id is never sent to Bicycle Cloud.
    private func chooseTTSEngine() {
        switch ttsEngine {
        case .bicycle: ttsVoice = BicycleCloudVoice.resolve(ttsVoice)
        case .system, .pocket: ttsVoice = PocketTTSVoice.resolve(ttsVoice)
        }
        try? AppSettings.shared.set(.tts, "ttsEngine", ttsEngine.rawValue)
        saveTTSVoice()
    }

    // MARK: - Saving

    // One key at a time, and only the keys this page owns.

    private func saveSmartTurn() {
        try? AppSettings.shared.set(.app, "smartTurnEnabled", smartTurnEnabled)
        // Smart Turn loads only the bundled model.
        try? AppSettings.shared.set(.app, "smartTurnModelPath", "")
    }

    private func saveNoSpeechTimeout() {
        try? AppSettings.shared.set(.app, "noSpeechTimeoutSeconds", noSpeechTimeoutSeconds)
        model.reloadVoiceTuning()
    }

    /// Not `asrModel`: `chooseRecognition` writes the engine.
    private func saveASRAdvanced() {
        let service = AppSettings.shared
        try? service.set(.asr, "streamingChunkSize", streamingChunkSize.rawValue)
        try? service.set(.asr, "nemotronChunkSize", nemotronChunkSize.rawValue)
        try? service.set(.asr, "nemotronLanguage", nemotronLanguage.rawValue)
        try? service.set(.asr, "asrPlacement", asrPlacement.rawValue)
    }

    /// The route keys are written by `chooseRoute`.
    private func saveVoiceLLM() {
        let service = AppSettings.shared
        try? service.set(.voiceLLM, "voiceEndpointModel", voiceEndpointModel)
        try? service.set(.voiceLLM, "voiceModelOverride", voiceModelOverride)
        try? service.set(.voiceLLM, "voiceEndpointBaseURL", voiceEndpointBaseURL)
        try? service.set(.voiceLLM, "voiceEndpointEffort", voiceEndpointEffort.rawValue)
        try? service.set(.voiceLLM, "voiceImageModels", voiceImageModels)
    }

    private func saveTTSVoice() {
        try? AppSettings.shared.set(.tts, "ttsVoice", ttsVoice)
        onTTSVoiceChanged()
    }

    private func saveTTSAdvanced() {
        let service = AppSettings.shared
        try? service.set(.tts, "ttsPlacement", ttsPlacement.rawValue)
        try? service.set(.tts, "speechGranularity", speechGranularity.rawValue)
        try? service.set(.tts, "firstChunkCharacters", Int(firstChunkCharacters))
    }
}

struct RecognitionDownloadStatus: View {
    let model: SpeechModel
    let manager: SpeechModelManager

    var body: some View {
        HStack(spacing: Space.md) {
            switch manager.state(for: model) {
            case .notInstalled:
                Label("Not downloaded", systemImage: "arrow.down.circle")
                    .font(Typography.label).foregroundStyle(.secondary)
                Button("Download") { manager.install(model) }
                    .controlSize(.small)
                    .disabled(manager.isInstalling)
            case let .installing(fraction, bytes):
                ProgressView(value: fraction).frame(width: 140)
                Text("\(SpeechModelManager.describe(bytes)) downloaded")
                    .font(Typography.label).foregroundStyle(.secondary).monospacedDigit()
                Button("Cancel") { manager.cancelInstall() }
                    .controlSize(.small)
            case let .installed(bytes):
                Label("On this Mac · \(SpeechModelManager.describe(bytes))", systemImage: "checkmark.circle")
                    .font(Typography.label).foregroundStyle(.secondary)
            case let .usingCustomFolder(path):
                Label("Using your folder · \(path)", systemImage: "folder")
                    .font(Typography.label).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            case let .failed(reason):
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(Typography.label).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Try again") { manager.install(model) }
                    .controlSize(.small)
                    .disabled(manager.isInstalling)
            }
            Spacer()
        }
    }
}

/// Saves on each edit, parsed as it is read back. `following` feeds the note on how many reach Flux's token budget.
struct KeywordsField: View {
    let following: [String]
    let save: ([String]) -> Void
    @State private var text: String

    init(keywords: [String], following: [String] = [], save: @escaping ([String]) -> Void) {
        self.following = following
        self.save = save
        _text = State(initialValue: keywords.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Space.sm) {
            TextEditor(text: $text)
                .font(Typography.body)
                .frame(minHeight: 80, maxHeight: 160)
                .frame(maxWidth: 320)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
                .onChange(of: text) { _, newValue in
                    save(VoiceTranscriptionVocabulary.parseKeywords(newValue))
                }
            if let budgetNote {
                Text(budgetNote)
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var budgetNote: String? {
        let combined = VoiceTranscriptionVocabulary.parseKeywords(
            (VoiceTranscriptionVocabulary.parseKeywords(text) + following).joined(separator: "\n"))
        let reaching = VoiceTranscriptionVocabulary.fluxUserKeywordCount(combined)
        guard reaching < combined.count else { return nil }
        return "Bicycle Cloud listens for the first \(reaching) keywords. The rest still reach the voice model."
    }
}

/// Shows what is sent to the recogniser for the board, in order, via the same calls a conversation makes.
struct BoardRecognitionTermsList: View {
    let model: AppModel
    let asrModel: ASRModelChoice
    let generalRevision: Int

    private struct Key: Equatable {
        let boardID: UUID?
        let asrModel: ASRModelChoice
        let generalRevision: Int
    }

    struct Listing: Equatable {
        let boardID: UUID
        let sent: [String]
        let leftOut: Int
        let takesList: Bool
    }

    @State private var listing: Listing?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            if let board = model.selectedBoard {
                Text("Also listening for on \(board.name)")
                    .font(Typography.label)
                if let listing, listing.boardID == board.id {
                    content(listing)
                } else {
                    Text("Reading the board's terms.")
                        .font(Typography.label)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Board terms appear here when a board is open.")
                    .font(Typography.label)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: Key(boardID: model.selectedBoard?.id, asrModel: asrModel, generalRevision: generalRevision)) {
            await load()
        }
    }

    @ViewBuilder
    private func content(_ listing: Listing) -> some View {
        if !listing.takesList {
            Text(asrModel == .nemotron
                 ? "Nemotron is given a keyword list only when you or this board have keywords of your own."
                 : "The selected recognition model does not take a keyword list.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if listing.sent.isEmpty && listing.leftOut == 0 {
            Text("No board terms found yet.")
                .font(Typography.label)
                .foregroundStyle(.secondary)
        } else {
            ScrollView {
                Text(listing.sent.joined(separator: "\n"))
                    .font(Typography.body)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: 320, maxHeight: 160)
            if listing.leftOut > 0 {
                Text("Recognition listens for these \(listing.sent.count) terms. \(listing.leftOut) more "
                     + "from this board are left out: they are past its limit or too short to help.")
                    .font(Typography.label)
                    .foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func load() async {
        guard let board = model.selectedBoard else {
            listing = nil
            return
        }
        let harness = model.manager.keywordHarness(forSessionID: board.sessionID)
        let keywords = RecognitionKeywords.resolve(board: board, harness: harness, source: AppRecognitionKeywords())
        let general = Set(AppSettings.recognitionKeywords.map { $0.lowercased() })
        let control = Set(VoiceTranscriptionVocabulary.controlKeywords.map { $0.lowercased() })
        let spec = RecogniserSpec.resolve(model: asrModel, tuning: AppSettings.current,
                                          nemotronCustomDirectory: VoicePipelineFactory.nemotronCustomDirectory())
        let memoryStore = model.voice.memoryStore
        let provider = model.boardContextProvider
        let boardID = board.id
        let folder = board.cwd
        // Reads the knowledge base from disk: off the main thread.
        let result = await Task.detached(priority: .utility) { () -> Listing in
            let projectTerms = VoicePipelineFactory.boardProjectTerms(
                boardID: boardID, folder: folder, memoryStore: memoryStore, provider: provider)
            let terms = VoiceTranscriptionVocabulary.recognitionTerms(
                userKeywords: keywords, projectTerms: projectTerms)
            // Not the general keywords and not Canvas's control words.
            var seen = general.union(control)
            let boardTerms = (keywords + projectTerms).filter { term in
                let key = term.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return !key.isEmpty && seen.insert(key).inserted
            }
            guard let vocabulary = spec.recognitionVocabulary(terms) else {
                return Listing(boardID: boardID, sent: boardTerms, leftOut: 0, takesList: false)
            }
            let boardKeys = Set(boardTerms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            var sentSeen = Set<String>()
            let sent = vocabulary.filter { term in
                let key = term.lowercased()
                return boardKeys.contains(key) && sentSeen.insert(key).inserted
            }
            return Listing(boardID: boardID, sent: sent, leftOut: boardTerms.count - sent.count, takesList: true)
        }.value
        guard !Task.isCancelled else { return }
        listing = result
    }
}
