import Base
import Runtime
import KnowledgeBase
import Perceive
import Decide
import Compose
import Stage
import Work
import CanvasAssembly
import EmbeddingKit
import Foundation

// Wiring only: real adapters handed to the processors in `Sources/CanvasCore/Processors/`. Logic that needs a test does not belong here.
//
//   MicrophoneSource → VAD → InterruptionController → ASR → UserContext
//     → LLM → AssistantContext → ConfirmationGate → DispatchSink
//     → Chunker → Speaker → Trace → OutcomeGate
//
// `DispatchSink` sits before the chunker so a barge-in flush cannot delete a confirmed dispatch.
// `Trace` needs frames in both directions; `SpeakerSink` pushes TTSStarted/TTSStopped downstream too.
// `OutcomeGate` is last: it enforces one `OutcomeFrame` per started turn, including Trace's `.abandoned`.
enum VoicePipelineFactory {

    enum AssistantResponseEvent: Sendable {
        case started
        case delta(String)
        case generationEnded
        case committed
    }

    enum ASRChoice: Sendable {
        case englishOnlyFast   // EouStreamingASR — 120M, English only
        case multilingual      // ParakeetStreamingASR — 0.6B, 25 languages
        case nemotronMultilingual // NemotronStreamingASR — 0.6B, broad multilingual
        case bicycleCloud           // BicycleCloudStreamingASR — Deepgram Flux via Bicycle

        static func fromSettings(_ settings: VoiceTuningSettings = AppSettings.current) -> ASRChoice {
            switch settings.asrModel {
            case .eou: return .englishOnlyFast
            case .parakeet: return .multilingual
            case .nemotron: return .nemotronMultilingual
            case .bicycleCloud: return .bicycleCloud
            }
        }

        var model: ASRModelChoice {
            switch self {
            case .englishOnlyFast: return .eou
            case .multilingual: return .parakeet
            case .nemotronMultilingual: return .nemotron
            case .bicycleCloud: return .bicycleCloud
            }
        }
    }

    /// `nil` means FluidAudio's managed cache.
    static func nemotronCustomDirectory() -> URL? {
        let speechSettings = SpeechModelSettingsStore().load()
        guard speechSettings.selectedID == SpeechModelCatalog.streamingNemotron.id else { return nil }
        return speechSettings.customPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    static func makeTranscriber(
        _ spec: RecogniserSpec,
        terms: VoiceTranscriptionVocabulary.RecognitionTerms? = nil
    ) -> any StreamingTranscribing {
        let terms = terms ?? VoiceTranscriptionVocabulary.recognitionTerms(userKeywords: [], projectTerms: [])
        let vocabulary = spec.recognitionVocabulary(terms)
        switch spec {
        case let .eou(chunkSize, placement):
            // The chunk size selects the weights as well as the decode mode; placement selects the chip.
            return EouStreamingASR(chunkSize: chunkSize, placement: placement)
        case .parakeet:
            return ParakeetStreamingASR()
        case let .nemotron(customDirectory, chunkSize, language, placement):
            return NemotronStreamingASR(
                customDirectory: customDirectory,
                chunkSize: chunkSize,
                language: language,
                placement: placement,
                recognitionTerms: vocabulary ?? [])
        case .bicycleCloud:
            return BicycleTranscriptionWebSocketOpener.makeStreamingASR(keyterms: vocabulary)
        }
    }

    /// Read once when a conversation opens; Flux takes its keyterms only at session start.
    static func boardProjectTerms(boardID: UUID?, folder: String?, memoryStore: (any WorkingMemoryStore)?,
                                  provider: BoardContextProvider?) -> [String] {
        guard let boardID else { return [] }
        let memory = (try? memoryStore?.load(boardID: boardID))?.transcriptionKeywords ?? []
        let files = provider?.record(for: boardID).facts.filesInPlay.map(\.source) ?? []
        let knowledge = folder.map { repoKnowledgeFolders(folder: $0) } ?? []
        let terms = BoardRecognitionTerms.terms(boardID: boardID, filesInPlay: files, memory: memory,
                                                knowledgeFolders: knowledge)
        AppModel.trace("recognition project terms board=\(boardID.uuidString.prefix(8)) count=\(terms.count)"
                       + " repo_folders=\(knowledge.count)")
        return terms
    }

    /// The worktree's overlay, when it has one, then the repository's base.
    static func repoKnowledgeFolders(folder: String,
                                     in repos: URL = SupportDirectories.reposDirectory) -> [URL] {
        guard !folder.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let identity = RepoIdentity.resolve(folder: folder)
        let overlay = identity.worktreeID.map {
            RepoKnowledgeBase.overlayDirectory(repoID: identity.repoID, worktreeID: $0, in: repos)
        }
        return (overlay.map { [$0] } ?? []) + [RepoKnowledgeBase.baseDirectory(repoID: identity.repoID, in: repos)]
    }

    enum FactoryError: LocalizedError {
        case noCredential(repoPath: String)
        /// Separate from `noCredential`, whose message points at a Claude token in `.env`.
        case endpointIncomplete(what: String)

        var errorDescription: String? {
            switch self {
            case let .noCredential(repoPath):
                return "No API credential found for repository \(repoPath). "
                     + "Add CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY to \(repoPath)/.env, "
                     + "or once for every board in ~/.canvas-mac/.env."
            case let .endpointIncomplete(what):
                return "Your own endpoint is not finished: \(what). "
                     + "Settings › Voice › Voice model has the model id and the base URL, "
                     + "and the key is saved beside them."
            }
        }
    }

    /// Bounded to the last few turns: "let's implement it" refers to recent ones, and more costs latency.
    private static let comprehensionEvidenceTurns = 12

    /// Past this a held typed-answer request is dropped, as a spoken one is.
    /// New work stops at the editable brief's Send action; no second spoken confirmation.
    static let confirmationPolicy: DispatchPolicy = .agentDecides
    private static let typedAnswerSeconds: TimeInterval = 600

    /// The Mac's audio front: microphone, VAD and recogniser with their barge-in hooks. The old chain and the shared engine both take it.
    static func audioFront(
        microphone: any ContinuousAudioCapturing, micMuted: LiveFlag?, vad: any VoiceActivityClassifying,
        confirmer: (any TurnConfirming)?, tier: TurnDetectionTier, turnTuning: TurnDetectionTuning,
        transcriber: any StreamingTranscribing, selection: (@Sendable () -> AnchoredTurnProcessor.Selection?)?,
        speechPlayer: any UtterancePlaying, onFatalError: (@Sendable (String) -> Void)?,
        onBargeIn: (@Sendable () -> Void)?, onUnheard: (@Sendable (UUID) async -> Void)?
    ) -> TurnChainBuilder.Audio {
        let capture = microphone as? MicrophoneCapture
        var head = TurnChainBuilder.Audio(
            capture: [
                ("microphone", MicrophoneSource(microphone: microphone, muted: micMuted, onFatalError: onFatalError)),
                ("vad", VADProcessor(classifier: vad, confirmer: confirmer, tier: tier, tuning: turnTuning)),
            ],
            transcriber: transcriber,
            anchor: selection.map { AnchoredTurnProcessor(selection: $0) })
        head.onBargeIn = onBargeIn
        // Silence the player the instant barge-in is decided, ahead of the reset's trip through the pipeline.
        if let streamingPlayer = speechPlayer as? any ReplyStreamingUtterancePlaying {
            head.onSilence = { streamingPlayer.silenceNow() }
        }
        head.unheardSpeech = (diagnostics: { capture?.echoDiagnostics ?? "echo=unknown" }, onUnheard: onUnheard)
        return head
    }

    static func build(
        sessionID: String,
        repoPath: String,
        boardName: String? = nil,
        // `nil` means the model the user picked (`ASRChoice.fromSettings`).
        asrChoice: ASRChoice? = nil,
        // `nil` means the user's saved tuning; the chunker needs it for engine-dependent first-cut size.
        voiceTuning: VoiceTuningSettings? = nil,
        microphone: any ContinuousAudioCapturing = MicrophoneCapture(),
        /// While set, `MicrophoneSource` sends silence in place of each captured chunk.
        micMuted: LiveFlag? = nil,
        sender: any VoiceStreaming = URLSessionSender(),
        /// Used only when the voice model's route is Bicycle Cloud too.
        bicycleChain: (session: BicycleCloudSpeechSession, isEnabled: @Sendable () -> Bool)? = nil,
        speechPlayer: any UtterancePlaying = SystemUtterancePlayer(),
        /// Shared so confirmations, replies and announcements stay ordered on one TTS session.
        speechQueue: SpeechQueue? = nil,
        speaker sharedSpeaker: QueueSpeaker? = nil,
        dispatcher: any VoiceDispatching,
        // `nil` loads `LiveSileroVAD`. Smart Turn enters here too; set `turnTuning` with it.
        vad injectedVAD: (any VoiceActivityClassifying)? = nil,
        /// Explicit so an absent model degrades visibly to Tier 3.
        confirmer: (any TurnConfirming)? = nil,
        turnDetectionTier: TurnDetectionTier = .three,
        // Lets Talk-click preparation load the ASR before the microphone opens.
        transcriber injectedTranscriber: (any StreamingTranscribing)? = nil,
        // Must be ~200 ms when `vad` is Smart Turn and 900 ms otherwise, or Smart Turn's latency win is lost.
        turnTuning: TurnDetectionTuning = TurnDetectionTuning(candidateSilence: 0.9),
        // `Pipeline` stops on a fatal `ErrorFrame` without telling the caller why; this reports it.
        onFatalError: (@Sendable (String) -> Void)? = nil,
        // Tells a loop island playing narration (outside the pipeline) to hold.
        onBargeIn: (@Sendable () -> Void)? = nil,
        // When the recogniser returns no words for speech, say it was not caught.
        onUnheardSpeech: (@Sendable (UUID) -> Void)? = nil,
        // `nil` keeps the in-memory-only behaviour `VoiceCheck` relies on.
        conversationLedger: (any ConversationLedger & TurnIDReading)? = nil,
        memoryStore: (any WorkingMemoryStore)? = nil,
        boardRetrieval: BoardRetrievalService? = nil,
        indexingInProgress: (@Sendable (UUID) -> Bool)? = nil,
        // Where a `recall` past its one-second budget sends the question; `nil` answers without the index.
        recallFallback: (any RecallFallback)? = nil,
        conversationScope: ConversationScope? = nil,
        boardContextProvider: BoardContextProvider? = nil,
        recognitionKeywords: [String] = [],
        onTurnRecorded: (@MainActor (ConversationScope, Bool) -> Void)? = nil,
        // Read once per turn, never cached: elapsed times go stale. Compute on the main actor before the turn.
        inFlight: (@Sendable () -> String?)? = nil,
        guide: (@Sendable () -> String?)? = nil,
        routeQuestionHeld: (@Sendable () -> Bool)? = nil,
        // Defaults are an empty board and staging that runs nothing.
        boardState: any BoardStateProvider = EmptyBoardStateProvider(),
        staging: any PlanStaging = NoPlanStaging(),
        recentlyFinishedTask: (@Sendable () -> UUID?)? = nil,
        dispatchSheetScope: (@Sendable () -> ConversationScope?)? = nil,
        // Closures below are read per turn, never cached.
        canvas: (@Sendable () -> String?)? = nil,
        recentUserDrawing: (@Sendable () -> [String]?)? = nil,
        sketchSelection: (@Sendable () -> [SketchSelection])? = nil,
        laserMarks: (@Sendable () -> LaserMarks?)? = nil,
        /// The board half of an agent brief, from the board's one builder; the flag adds the notepad.
        briefBoard: (@Sendable (_ usesNotepad: Bool, _ islandID: String?) async -> TaskBrief.Board)? = nil,
        // The paste tray; its items go on the turn record with the words.
        pastedItem: (@Sendable () -> PastedItem?)? = nil,
        pastedItems: (@Sendable () -> [PastedItem])? = nil,
        sketchPlan: (@Sendable () -> DrawnPlan?)? = nil,
        // `nil` leaves `AnchoredTurnProcessor` out of the chain.
        selection: (@Sendable () -> AnchoredTurnProcessor.Selection?)? = nil,
        fireCue: (@Sendable (Address) -> Void)? = nil,
        resetCues: (@Sendable (CueReset) -> Void)? = nil,
        presentIsland: DispatchSink.Presenter? = nil,
        presentWhiteboard: DispatchSink.Presenter? = nil,
        browserTabs: (any BrowserTabVoicing)? = nil,
        // Clears the narration ring once the assistant turn commits, so a sentence is told once.
        onNarrationConsumed: (@Sendable () -> Void)? = nil,
        // `nil` means the island and the bell answer every consent.
        onConsentReply: (@Sendable (String, ConsentVoiceOutcome) async -> ConsentReplyAction)? = nil,
        openSpokenConsent: (@Sendable () async -> ConsentQuestionFrame?)? = nil,
        // The Core gate keeps the pending dispatch and supplies the only resolver.
        onConfirmationTimeout: (@Sendable (ConfirmationPrompt,
                                            @escaping @Sendable (ConfirmationDecision) async -> Void) async -> Void)? = nil,
        // `nil` still runs the check and holds work; it just writes no row. The board is bound by `VoiceModel`.
        recordComprehensionSignal: (@Sendable (ComprehensionSignal, Anchor) throws -> Void)? = nil,
        comprehensionPrior: (@Sendable () async -> ComprehensionCheck.Prior?)? = nil,
        // A non-nil tap is spliced in behind that stage: each node consumes its input frame, so a tail observer sees nothing.
        /// Called from inside the context closure: the last moment the context exists as values.
        onModelContext: (@Sendable (VoiceModelContextReport) async -> Void)? = nil,
        tap: (@Sendable (String) -> (any FrameProcessor)?)? = nil,
        /// `.committed` arrives only after the history aggregator handles `TTSStoppedFrame`.
        onAssistantResponse: (@Sendable (AssistantResponseEvent) async -> Void)? = nil,
        onSpeechStarted: (@Sendable (String) async -> Void)? = nil,
        /// Typed turns: no microphone, VAD, ASR or anchor node, and a speaker over a silent queue.
        textOnly: Bool = false
    ) async throws -> Built {
        let selectedTuning = voiceTuning ?? AppSettings.current
        let credential: VoiceCredential
        let activeSender: any VoiceStreaming
        // A custom endpoint stays direct unless its own Bicycle checkbox is on; Bicycle owns model selection and fallback.
        let usesBicycleFastMode = selectedTuning.usesBicycleVoice
        let bicycleSpeechVoice = selectedTuning.ttsEngine == .bicycle
            ? BicycleCloudVoice.resolve(selectedTuning.ttsVoice) : nil
        // Speech cues only when Bicycle both answers and speaks; strip them from shown and saved text.
        let stripsSpeechCues = usesBicycleFastMode
            && bicycleSpeechVoice.map(BicycleCloudVoice.isExpressive) == true
        if usesBicycleFastMode {
            credential = FastMode.credential
            let voicedSender: any VoiceStreaming = bicycleSpeechVoice.map {
                BicycleVoiceHeaderSender(base: sender, voice: $0)
            } ?? sender
            if let bicycleChain {
                activeSender = BicycleChainSender(fallback: voicedSender, session: bicycleChain.session,
                                                isEnabled: bicycleChain.isEnabled)
            } else {
                activeSender = voicedSender
            }
        } else { switch selectedTuning.modelChoice {
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            guard await ChatGPTVoiceAccount.shared.isConnected() else {
                throw FactoryError.noCredential(repoPath: repoPath)
            }
            credential = VoiceCredential(kind: .chatGPTSubscription, token: "")
            activeSender = ChatGPTAuthorizedSender()
        case .claudeHaiku, .gpt41MiniAPI:
            guard let resolved = VoiceCredential.resolve(for: selectedTuning.modelChoice, repoPath: repoPath) else {
                throw FactoryError.noCredential(repoPath: repoPath)
            }
            credential = resolved
            activeSender = sender
        case .cursorAgent:
            guard CursorRunner.defaultCandidateBinaries()
                .contains(where: { FileManager.default.isExecutableFile(atPath: $0) })
            else {
                throw FactoryError.noCredential(repoPath: repoPath)
            }
            credential = VoiceCredential(kind: .cursorCLI, token: "", baseURL: "http://127.0.0.1/")
            // Spoken turns are read-only (`CursorRunner.voiceGovernanceArguments`), never `--force`.
            activeSender = CursorVoiceSender(
                repoPath: repoPath,
                model: selectedTuning.voiceModelID)
        case .customEndpoint:
            // Each missing field is named separately so the error points at the real gap.
            guard !selectedTuning.voiceModelID.isEmpty else {
                throw FactoryError.endpointIncomplete(what: "no model id")
            }
            guard !selectedTuning.resolvedVoiceEndpointBaseURL.isEmpty else {
                throw FactoryError.endpointIncomplete(what: "no base URL")
            }
            // A local model takes no key; the empty token sends no Authorization header.
            guard let key = EndpointKey.resolve(
                for: .voice, sharing: selectedTuning.voiceSharesAuthoringEndpoint)
                ?? (CustomEndpoint.isLocal(base: selectedTuning.resolvedVoiceEndpointBaseURL) ? "" : nil)
            else {
                throw FactoryError.endpointIncomplete(
                    what: "no key saved for \(selectedTuning.resolvedVoiceEndpointBaseURL)")
            }
            credential = VoiceCredential(
                kind: .customAPIKey, token: key,
                baseURL: selectedTuning.resolvedVoiceEndpointBaseURL,
                effort: selectedTuning.voiceEndpointEffort)
            let keyLane = selectedTuning.voiceSharesAuthoringEndpoint ? "authoring" : "voice"
            AppModel.trace("llm custom credential \(credential.description) keychain_lane=\(keyLane) key_chars=\(key.count)")
            activeSender = sender
        }
        }
        // No token, no secret.
        AppModel.trace(
            "llm route \(credential.kind.rawValue) wire \(credential.wireFormat.rawValue) "
            + "model \(usesBicycleFastMode ? (BicycleCloudModels.current.slot(for: BicycleCloudModels.Purpose.voice)?.model ?? FastMode.modelID) : selectedTuning.voiceModelID)")

        // A typed turn must not wait on a model it never uses.
        let vad: (any VoiceActivityClassifying)?
        if textOnly {
            vad = nil
        } else if let injectedVAD {
            vad = injectedVAD
        } else {
            vad = try await LiveSileroVAD.load()
        }

        let transcriber: (any StreamingTranscribing)?
        if textOnly {
            transcriber = nil
        } else if let injectedTranscriber {
            transcriber = injectedTranscriber
        } else {
            // Project terms go in once, at open.
            let projectTerms = boardProjectTerms(boardID: conversationScope?.boardID, folder: repoPath,
                                                 memoryStore: memoryStore, provider: boardContextProvider)
            transcriber = makeTranscriber(RecogniserSpec.resolve(
                model: asrChoice?.model,
                tuning: selectedTuning,
                nemotronCustomDirectory: nemotronCustomDirectory()),
                terms: VoiceTranscriptionVocabulary.recognitionTerms(
                    userKeywords: recognitionKeywords, projectTerms: projectTerms))
        }

        // `context` must be synchronous and non-throwing but `assemble` throws: assemble once here (throwing fails `build`), then reuse the last good read.
        var resume: ConversationResume
        if let conversationLedger, let conversationScope {
            resume = ConversationResume.read(ledger: conversationLedger, scope: conversationScope)
            if AppModel.tracing {
                AppModel.trace("conversation resumed: \(resume.turns.count) turn(s), summary \(resume.summary == nil ? "absent" : "present")"
                               + (textOnly ? " (text-only)" : ""))
            }
        } else {
            resume = ConversationResume(summary: nil, turns: [])
        }
        // A spoken turn the last conversation heard and did not answer is asked again; drop it from replayed turns so it is not sent twice.
        if !textOnly, let conversationScope,
           let trimmed = LostSpokenTurn.turnsWithoutCarried(resume.turns, scope: conversationScope) {
            resume = ConversationResume(summary: resume.summary, turns: trimmed)
        }
        let resumedSummary = resume.summary

        // Read once: fixed for the conversation and above the cache boundary. Two-second budget; over it the block is absent.
        let currentState = await CurrentState.read(using: ShellCurrentStateReader(repoPath: repoPath))

        // `assemble` reloads the memory on each call, so a save between turns reaches the next turn.
        let memoryBoardID = conversationScope?.boardID
        let voiceContext = VoiceContext(store: FactStore(), memoryStore: memoryStore)
        let initialContext = try voiceContext.assemble(sessionID: sessionID, conversationSummary: resumedSummary,
                                                       currentState: currentState, inFlight: inFlight?(),
                                                       boardID: memoryBoardID,
                                                       userKeywords: recognitionKeywords,
                                                       indexingInProgress: memoryBoardID.map {
                                                           indexingInProgress?($0) ?? false
                                                       } ?? false)
        if let memoryBoardID {
            Trace.line(WorkingMemoryTrace.conversationLine(boardID: memoryBoardID,
                                                                     memoryVersion: initialContext.memoryVersion))
        }
        let contextCache = ContextCache(initialContext)
        contextCache.conversationSummary = resumedSummary
        contextCache.currentState = currentState
        contextCache.boardID = memoryBoardID
        contextCache.userKeywords = recognitionKeywords
        contextCache.indexingInProgress = indexingInProgress

        // One history shared by both aggregators so the model sees its own replies. Summarisation triggers on the turn path, in the background.
        // `live` is set before the scheduler can fire.
        let live = LiveSummaryBox()
        let scheduler: ConversationSummaryScheduler? = conversationLedger.flatMap { ledger in
            conversationScope.map { scope in
                ConversationSummaryScheduler(scope: scope, ledger: ledger, onOutcome: { outcome in
                    AppModel.trace("summary regenerated: \(outcome)")
                    guard let summary = live.value else { return }
                    Task {
                        await summary.landed(outcome)
                        // The summary and the turns it covers move together.
                        if let text = await summary.text { contextCache.conversationSummary = text }
                    }
                })
            }
        }
        let history: ConversationHistoryStore
        if let conversationLedger, let conversationScope {
            history = resume.history(ledger: conversationLedger, scope: conversationScope) { speaker in
                if scheduler?.turnRecorded() == true, let summary = live.value {
                    Task { await summary.regenerationStarted() }
                }
                // Hop to the main actor; never block the turn path. Only the voice agent's reply commits the turn.
                let replied = speaker == .canvas
                if let onTurnRecorded { Task { @MainActor in onTurnRecorded(conversationScope, replied) } }
                if replied, let notepadStaging = staging as? AppPlanStaging {
                    Task { await notepadStaging.notepadExchangeCompleted() }
                }
            }
        } else {
            history = ConversationHistoryStore(ConversationHistory(messages: resume.turns))
        }

        live.value = LiveSummary(history: history, text: resumedSummary)

        // VAD is evidence only: playback stays at full volume until there is voice activity and decoded text, then cuts.
        // The text-only pipeline uses a silent player so nothing is heard and no audio device opens.
        let speakerQueue = VoiceChain.speakerQueue(textOnly: textOnly, shared: speechQueue, player: speechPlayer)
        let streamingPlayer = speechPlayer as? any ReplyStreamingUtterancePlaying

        // The voice lane is required (checked above); a missing authoring lane is wired as nil so the comprehension classifiers throw and the gate traces "no check".
        let voiceLane = try ClassifierRoute.voice(settings: selectedTuning, credential: credential)
        AppModel.trace("classifier route \(voiceLane)")
        // On Bicycle Cloud the health route declares image support, re-read each turn; elsewhere it is the person's per-model mark.
        let imageModels = selectedTuning.voiceImageModels
        let voiceModelID = voiceLane.model
        let voiceSeesImages: @Sendable () -> Bool = {
            VoiceImageModels.voiceSeesImages(onBicycleCloud: usesBicycleFastMode,
                                             bicycleDeclares: BicycleVoiceCapabilities.declaredVoiceImages,
                                             list: imageModels, model: voiceModelID)
        }
        if usesBicycleFastMode {
            Task {
                let probe = await BicycleVoiceCapabilities.probe()
                AppModel.trace("voice images \(probe.voiceImages != false ? "sent" : "path only") "
                               + "(Bicycle declares \(probe.voiceImages.map(String.init) ?? "nothing"), "
                               + "host \(probe.reachable ? "reachable" : "unreachable"))")
            }
        } else {
            AppModel.trace("voice images \(voiceSeesImages() ? "sent" : "path only") model \(voiceModelID)")
        }
        // Every System One call takes the Decision making route, resolved per call so Settings changes apply next call.
        let systemOne: @Sendable () -> JevEndpoint? = { SystemOneConfiguration.current.resolvedEndpoint }
        let contextBoardID = conversationScope?.boardID
        let readBoardContext: (@Sendable () -> BoardContext?)?
        let reportFilesInPlay: (@Sendable ([VoiceTurnRoutingInput.FileInPlay]) -> Void)?
        if let provider = boardContextProvider, let boardID = contextBoardID {
            readBoardContext = { provider.record(for: boardID) }
            reportFilesInPlay = { files in
                provider.setFilesInPlay(ids: files.map { ($0.id, $0.path, $0.title) }, for: boardID)
            }
        } else {
            readBoardContext = nil
            reportFilesInPlay = nil
        }
        // When Jev is down, a signed-in person's turn is decided by Bicycle Cloud's fast model; otherwise by their own voice route.
        let jevFallback: (sender: any VoiceStreaming, route: ClassifierRoute)
        if !usesBicycleFastMode, await MainActor.run(body: { BicycleAccount.shared.isSignedIn }),
           let cloudRoute = try? ClassifierRoute.voice(settings: selectedTuning, credential: FastMode.credential) {
            jevFallback = (sender, cloudRoute)
        } else {
            jevFallback = (activeSender, voiceLane)
        }
        let turnRouter = LiveVoiceTurnRouter.make(
            systemOne: systemOne,
            sender: jevFallback.sender,
            fallbackRoute: jevFallback.route,
            thresholds: { DevModeStore.shared.effective },
            logsCalls: { DevModeStore.shared.logsRouterCalls },
            boardContext: readBoardContext,
            onFilesInPlay: reportFilesInPlay
        )
        AppModel.trace(systemOne().map { "turn router System One \($0.url.host ?? "?") model=\($0.model); voice fallback on failure" }
                       ?? "turn router System One not configured; voice fallback active")
        var authoringLane: ClassifierRoute?
        var authoringSender: any VoiceStreaming = sender
        if let authoringCredential = await AppRoutes.authoringCredential(tuning: selectedTuning) {
            do {
                let lane = try ClassifierRoute.authoring(settings: selectedTuning, credential: authoringCredential)
                authoringLane = lane
                AppModel.trace("classifier route \(lane)")
            } catch {
                AppModel.trace("classifier route lane=authoring unavailable — \(error.localizedDescription); "
                               + "the comprehension checks will decline")
            }
            // Only this sender knows how to attach the subscription bearer at send time.
            if authoringCredential.kind == .chatGPTSubscription {
                authoringSender = ChatGPTAuthorizedSender()
            }
        } else {
            AppModel.trace("classifier route lane=authoring unavailable — no credential for "
                           + "\(selectedTuning.authoringRoute.rawValue); the comprehension checks will decline")
        }

        // `@unchecked`: the closure runs one turn at a time, serialised by the pipeline.
        let previousPrefixHash = PrefixHashBox()
        // So the brief composer reads working memory exactly as the voice model did on the dispatching turn.
        let lastAssembled = AssembledContextBox()

        // Warmed when the conversation opens so the first spoken turn pays for neither embedder nor indexing.
        let speculativeRetrieval = AppSettings.boardRetrieval.speculative
        let boardRetriever: (any BoardRetrieving)? = {
            guard AppSettings.retrievalEnabled,
                  let boardRetrieval, let boardID = conversationScope?.boardID else { return nil }
            boardRetrieval.warm(boardID: boardID, repoPath: repoPath)
            let retrievalSettings = AppSettings.boardRetrieval
            let settingFloor = retrievalSettings.jevRelevanceFloor
            // With no System One route the rerank fails fast and the wrapper keeps the fused order.
            let mode = retrievalSettings.rerankMode
            let usesJev = mode == .jev || (mode == .local && ColbertReranker.shared.modelState != .ready)
            if usesJev, systemOne() == nil {
                AppModel.trace("board rerank uses Jev but no System One route exists yet; keeping fused order until one does")
            }
            if mode == .local {
                // Off the turn path; one tiny run also warms ONNX Runtime.
                Task.detached(priority: .utility) {
                    _ = try? ColbertReranker.shared.score(query: "warm up", passages: [(nil, "warm up")])
                }
            }
            let reranker: any BoardReranking = retrievalSettings.reranker(
                local: ColbertReranker.shared,
                jev: JevBoardReranker(endpoint: systemOne,
                                      callLog: { DevModeStore.shared.routerCallLog }),
                floor: { DevModeStore.shared.effectiveRelevanceFloor(setting: settingFloor) },
                trace: { Trace.line($0) })
            AppModel.trace("board retrieval on board=\(boardID.uuidString.prefix(8)) "
                           + "rerank=\(mode.rawValue) "
                           + "local_model=\(ColbertReranker.shared.modelState.rawValue) "
                           + "keyword_search=\(retrievalSettings.keywordSearchEnabled) "
                           + "speculative=\(retrievalSettings.speculative)")
            let retriever = boardRetrieval.retriever(boardID: boardID, reranker: reranker,
                                                     keywordSearchEnabled: retrievalSettings.keywordSearchEnabled,
                                                     knobs: { DevModeStore.shared.effectiveRetrieval })
            guard let boardContextProvider else { return retriever }
            return BoardContextObservingRetriever(base: retriever, provider: boardContextProvider, boardID: boardID)
        }()
        let readTurnContext: @Sendable () -> TurnContextRead = {
            let canvasBlock = canvas?()
            let drawing = recentUserDrawing?()
            let inFlightBlock = inFlight?()
            let sketch = sketchSelection?() ?? []
            let seesImages = voiceSeesImages()
            // Captured once per turn; a capture an earlier turn's record holds reaches this turn through its history.
            let marks = laserMarks?()
            let trayPastes = pastedItems?() ?? pastedItem?().map { [$0] } ?? []
            let folder = contextBoardID.map { DocumentImageFiles.boardFolder($0) }
            let attachments = TurnRecords.unclaimed(trayPastes.map { TurnAttachment($0) }
                + [marks.flatMap { TurnAttachment.marked($0, folder: folder) }].compactMap { $0 })
            let laser = attachments.first { if case .laser = $0 { true } else { false } }
            let liveMarks = laser == nil ? nil : marks
            // Sent whether or not the model sees images; its screenshot rides the turn's own message.
            let laserLines = laser?.parts.filter { $0.image == nil }.map(\.line) ?? []
            LaserTurnMode.note(TurnTiming.LaserMode(rawValue: liveMarks?.turnMode ?? "none"))
            // The board's read document rides as a paste when no paste in the turn carries it.
            let withDocument = memoryBoardID.map { PastedItem.withBoardDocument(trayPastes, board: $0) }
            let pasted = withDocument?.items ?? trayPastes
            // With a record, the canvas, drawing and paste reads above only feed the trace line.
            let record = readBoardContext?()
            var assembled = contextCache.snapshot(refreshing: voiceContext, sessionID: sessionID,
                                                  inFlight: inFlightBlock, canvas: canvasBlock,
                                                  sketchSelection: sketch, turnImageLines: laserLines,
                                                  pastedItems: pasted,
                                                  recentUserDrawing: drawing, boardContext: record,
                                                  guide: guide?())
            assembled.attachments = attachments
            assembled.seesImages = seesImages
            assembled.images = seesImages ? VoiceImage.images(of: attachments) : []
            return TurnContextRead(assembled: assembled, canvasCharacters: canvasBlock?.count ?? 0,
                                   drawingSentences: record?.changes.events.count ?? drawing?.count ?? 0,
                                   sketchNodes: sketch.count,
                                   laserStrokes: liveMarks?.strokeCount,
                                   laserTargets: liveMarks?.resolution?.targets.count ?? 0,
                                   laserConfident: liveMarks?.resolution?.confident ?? false,
                                   laserImageSent: seesImages && laser?.parts.contains { $0.image != nil } == true,
                                   laserFallback: liveMarks?.fallbackReason,
                                   laserLines: laserLines,
                                   pastedItems: pasted.count,
                                   pastedCharacters: pasted.reduce(0) { $0 + $1.text.count },
                                   pastedContent: pasted.filter { $0.kind == .link }.map { item in
                                       let content = PastedContentStore.shared.content(islandID: item.islandID)
                                       guard let content else { return "none" }
                                       return content.characters > 0
                                           ? "\(content.traceName):\(content.characters)" : content.traceName
                                   },
                                   inFlightCharacters: inFlightBlock?.count ?? 0,
                                   boardDocument: withDocument?.added)
        }
        // The voice model's per-turn read is not on the main actor.
        let readCueTable: (@Sendable (TurnAnchor?, Bool) -> CueTable?)?
        if let provider = boardContextProvider, let boardID = contextBoardID {
            readCueTable = { anchor, whiteboardTurn in
                provider.cueTable(for: boardID, anchor: anchor, whiteboardTurn: whiteboardTurn)
            }
        } else {
            readCueTable = nil
        }
        let priorHistory: (@Sendable () async -> [ConversationMessage])?
        if textOnly {
            priorHistory = nil
        } else {
            priorHistory = { [history] in await history.messagesBeforePendingTurn }
        }
        var voiceTurnSpec = TurnChainBuilder.VoiceTurn(
            sender: activeSender,
            credential: credential,
            model: voiceLane.model,
            // Fresh `assemble` per turn; the cache is only a fallback for a failed disk read.
            context: {
                let read = readTurnContext()
                let assembled = read.assembled
                if let document = read.boardDocument {
                    Trace.line("document: context from board document ref=\(document.ref)"
                               + " pass1=\(document.passOne.count) read=\(document.characters) reason=no paste")
                }
                let pasteContentPart: String = read.pastedContent.isEmpty
                    ? "" : "paste content \(read.pastedContent.joined(separator: ",")), "
                if let boardID = memoryBoardID, let document = DocumentSourceStore.shared.document(board: boardID) {
                    Trace.line("document: context voice+jev ref=\(document.ref) title=\"\(document.title ?? "none")\""
                               + " reading=\(document.reading) read=\(document.characters) pass1=\(document.passOne.count)"
                               + " paste_content=\(read.pastedContent.joined(separator: ","))")
                }
                if read.laserStrokes != nil, let reason = read.laserFallback {
                    Trace.line("laser fallback=image reason=\(reason) sent=\(read.laserImageSent)")
                }
                if !read.laserLines.isEmpty {
                    Trace.line("laser prompt: " + String(read.laserLines.joined(separator: " | ").prefix(500))
                        .replacingOccurrences(of: "\n", with: " "))
                }
                // Only the volatile part past the cacheable prefix is counted; the preamble names pointing on every turn.
                var deixisText = String(assembled.prompt.dropFirst(assembled.cacheablePrefixLength))
                for line in read.laserLines { deixisText = deixisText.replacingOccurrences(of: line, with: "") }
                let deixisLower = deixisText.lowercased()
                let staleDeixis = deixisLower.components(separatedBy: "circled").count - 1
                    + deixisLower.components(separatedBy: "pointed").count - 1
                Trace.line(
                    "llm context: canvas \(read.canvasCharacters) chars, "
                        + "drawing \(read.drawingSentences) sentence(s), "
                        + "sketch selection \(read.sketchNodes) node(s), "
                        + "laser \(read.laserStrokes.map { "\($0) stroke(s) → \(read.laserTargets) target(s) confident=\(read.laserConfident) image=\(read.laserImageSent ? "sent" : "none")" } ?? "none"), "
                        + "paste \(read.pastedItems == 0 ? "none" : "\(read.pastedItems) item(s), \(read.pastedCharacters) chars"), "
                        + pasteContentPart
                        + "images \(assembled.images.count) (\(assembled.images.reduce(0) { $0 + $1.base64.count }) b64 chars), "
                        + "in-flight \(read.inFlightCharacters) chars"
                        + WorkingMemoryTrace.contextSuffix(enabled: memoryBoardID != nil,
                                                           memoryVersion: assembled.memoryVersion,
                                                           memoryCharacters: assembled.memoryCharacters)
                        + (staleDeixis > 0 ? " stale_deixis=\(staleDeixis)" : "")
                )
                // The prefix fingerprint shows whether the cache prefix held still; equal lengths are not equal prefixes.
                if Trace.isEnabled {
                    let detail = VoiceContextTrace.render(
                        assembled: assembled, previousPrefixHash: previousPrefixHash.value)
                    previousPrefixHash.value = detail.hash
                    Trace.line(detail.text)
                }
                if let onModelContext {
                    let report = VoiceModelContextReport(
                        stableCharacters: assembled.cacheablePrefixLength,
                        volatileCharacters: max(0, assembled.prompt.count - assembled.cacheablePrefixLength),
                        memoryVersion: assembled.memoryVersion,
                        inFlightCharacters: read.inFlightCharacters
                    )
                    Task { await onModelContext(report) }
                }
                if assembled.droppedMemoryEntries > 0 {
                    Trace.line(
                        "working memory capped at injection, dropped \(assembled.droppedMemoryEntries) entries")
                }
                lastAssembled.value = assembled
                return assembled
            },
            router: turnRouter,
            boardState: boardState,
            staging: staging,
            // An island or drawing goes straight to its builder, not behind the reply's text frames.
            presenter: DispatchSink.directPresenter(island: presentIsland, whiteboard: presentWhiteboard,
                                                    history: history)
        )
        voiceTurnSpec.speculativeContext = { readTurnContext().assembled }
        voiceTurnSpec.priorHistory = priorHistory
        voiceTurnSpec.retriever = boardRetriever
        voiceTurnSpec.speculativeRetrieval = speculativeRetrieval
        voiceTurnSpec.speculativeJev = AppSettings.speculativeJev
        // A board a past chat is being replayed onto asks nothing back.
        voiceTurnSpec.unsureBand = { [contextBoardID] in
            ChatReplayBoards.shared.isReplaying(contextBoardID) ? .send : AppSettings.unsureBand
        }
        // "Browse websites by voice (experimental)".
        voiceTurnSpec.browsesWebByVoice = { AppSettings.browsesWebByVoice }
        voiceTurnSpec.jevThresholds = { DevModeStore.shared.effective }
        // Per token or per word nothing is held: each piece is spoken as it arrives.
        voiceTurnSpec.holdsUnspokenTail = ![.token, .word].contains(selectedTuning.speechGranularity)
        voiceTurnSpec.speechChunker = SpeechChunker.config(settings: selectedTuning)
        voiceTurnSpec.routeQuestionHeld = { routeQuestionHeld?() ?? false }
        voiceTurnSpec.dispatchSheetScope = { dispatchSheetScope?() }
        voiceTurnSpec.recentlyFinishedTask = { recentlyFinishedTask?() ?? nil }
        voiceTurnSpec.cueTable = readCueTable
        voiceTurnSpec.browserTabs = browserTabs
        let unheard: (@Sendable (UUID) async -> Void)?
        if let onUnheardSpeech {
            unheard = { @Sendable operation in onUnheardSpeech(operation) }
        } else {
            unheard = nil
        }
        // Resolved here so a barge-in does not re-read a JSON file on the most latency-sensitive path.
        let tuning = selectedTuning
        let confirmationClassifier = LiveConfirmationClassifier(sender: activeSender, route: voiceLane)
        let confirmationGate = ConfirmationGate(
            classifier: confirmationClassifier,
            policy: Self.confirmationPolicy,
            // In the text-only lane the question is answered by typing, so it waits minutes, not 12 s.
            timeoutSeconds: textOnly ? Self.typedAnswerSeconds : 12,
            onConfirmationTimeout: textOnly ? nil : onConfirmationTimeout,
            consentClassifier: LivePermissionClassifier(sender: activeSender, route: voiceLane),
            onConsentReply: onConsentReply,
            openSpokenConsent: openSpokenConsent,
            // Seams are always wired; the router decides whether a check runs. A replayed board asks no comprehension check.
            comprehensionTrigger: ReplaySilencedComprehensionTrigger(
                base: LiveComprehensionTrigger(sender: authoringSender, route: authoringLane),
                boardID: contextBoardID),
            comprehensionGrader: LiveComprehensionGrader(sender: authoringSender, route: authoringLane),
            renderRouter: GatedGapRouter(mergeEnabled: tuning.explainBeforeMerge,
                                         implementEnabled: tuning.explainBeforeImplement,
                                         trace: { AppModel.trace($0) }),
            // Evidence is the pipeline's own history, bounded to recent turns; the brief alone says what to do, not what it does.
            comprehensionEvidence: { [history] in
                let recent = await history.messages.suffix(Self.comprehensionEvidenceTurns)
                return recent.map { "\($0.role == .user ? "You" : "Bicycle"): \($0.text)" }
                    .joined(separator: "\n")
            },
            comprehensionPrior: comprehensionPrior,
            recordSignal: recordComprehensionSignal,
            sketchPlan: sketchPlan,
            sessionID: sessionID,
            history: history,
            trace: { AppModel.trace($0) }
        )
        let dispatchSink = DispatchSink(
            dispatcher: dispatcher, history: history, briefBoard: briefBoard,
            islandPresenter: presentIsland,
            whiteboardPresenter: presentWhiteboard)
        if let documentStaging = staging as? AppPlanStaging {
            let editTerms = recognitionKeywords + boardProjectTerms(
                boardID: conversationScope?.boardID, folder: repoPath, memoryStore: memoryStore,
                provider: boardContextProvider)
            let editHistory = history
            await documentStaging.useBlockEditComposer(
                LiveBlockEditComposer.make(sender: activeSender, route: voiceLane), model: "voice",
                context: { (terms: editTerms, conversation: await editHistory.messages) })
        }
        if let documentStaging = staging as? AppPlanStaging {
            await documentStaging.useDrafting(
                LiveDocumentDrafter.make(sender: activeSender, route: voiceLane),
                draftInput: { [history, inFlight] utterance in
                    let conversation = await history.messages
                    let assembled = lastAssembled.value
                    let record = readBoardContext?()
                    var input = DocumentDraftInput(
                        utterance: utterance, conversation: conversation, workingMemory: assembled?.memoryText,
                        anchoredText: conversation.last(where: { $0.role == .user })
                            .flatMap { DocumentDrafter.anchoredText(in: $0.text) },
                        inFlight: inFlight?() ?? assembled?.inFlightText, boardName: boardName, cwd: repoPath,
                        topic: record?.conversation.topic,
                        filesInPlay: record?.facts.filesInPlay.map { "\($0.source) (\($0.title))" } ?? [],
                        assembledContext: assembled?.turnContextBlocks,
                        notepad: await (staging as? AppPlanStaging)?.notepadMarkdown())
                    input.boardNameIsPlaceholder = boardName.map(BoardFunName.isFunName) ?? false
                    input.appLogs = Telemetry.shared.logFilesForBriefs(folder: repoPath)
                    input.brief = await briefBoard?(false, nil) ?? TaskBrief.Board()
                    input.op = TurnRecords.latest(boardID: contextBoardID)?.op
                    return input
                })
        }
        if let notepadStaging = staging as? AppPlanStaging {
            await notepadStaging.useNotepadKeeper(
                LiveNotepadKeeper.make(sender: activeSender, route: voiceLane),
                messages: { [history] in await history.messages })
        }
        GuideLineComposer.set(LiveGuideLineComposer.make(sender: activeSender, route: voiceLane))
        // Reads the same settings `DispatchService` reads for whether a new dispatch stops for the person.
        HandOffLine.setDispatchAsksFirst { AppSettings.current.dispatchPolicy == .confirmEverything }
        if let changeMapStaging = staging as? AppPlanStaging {
            await changeMapStaging.useChangeMapNarrator(LiveChangeMapNarrator.make(sender: activeSender, route: voiceLane))
        }
        if let workflowStaging = staging as? AppPlanStaging {
            await workflowStaging.useWorkflowCompiler(LiveWorkflowCompiler.make(sender: activeSender, route: voiceLane))
        }
        let assistantResponseObserver = onAssistantResponse.map(AssistantResponseObserver.init)
        let spokenTextObserver: SpokenTextObserver? = onSpeechStarted != nil
            ? SpokenTextObserver(onSpeechStarted: onSpeechStarted)
            : nil

        // Runs between the aggregator and the voice model: the request exists and its context is not yet read.
        var turnStart: (any FrameProcessor)?
        if let boardContextProvider, let contextBoardID {
            boardContextProvider.setProjectRoot(repoPath, for: contextBoardID)
            PresentationSkillRegistry.shared.openRepo(repoPath, board: contextBoardID)
            CodebaseReader.refresh(board: contextBoardID, folder: repoPath)
            turnStart = TurnStartProcessor { request in
                await boardContextProvider.turnStarted(boardID: contextBoardID, messages: request.messages,
                                                       utterance: request.userUtterance,
                                                       operationID: request.operationID)
            }
        }

        // One speaking rate for mid-chunk cues; text-only cues fire as text is shown.
        var speech = TurnChainBuilder.Speech(queue: speakerQueue, speaker: sharedSpeaker)
        speech.playedReplySeconds = { streamingPlayer?.playedReplySeconds }
        speech.fireCue = fireCue
        speech.resetCues = resetCues
        speech.cueCharactersPerSecond = BicycleCloudSpeechSession.fallbackCharactersPerSecond
        speech.makeChunker = { SpeechChunker(settings: tuning) }
        speech.stripsSpeechCues = stripsSpeechCues
        speech.onCommitted = onNarrationConsumed

        var audio: TurnChainBuilder.Audio?
        if !textOnly, let vad, let transcriber {
            audio = audioFront(microphone: microphone, micMuted: micMuted, vad: vad, confirmer: confirmer,
                               tier: turnDetectionTier, turnTuning: turnTuning, transcriber: transcriber,
                               selection: selection, speechPlayer: speechPlayer, onFatalError: onFatalError,
                               onBargeIn: onBargeIn, onUnheard: unheard)
        }

        // Names exist so `tap` can address a position.
        let chain = await TurnChainBuilder.build(
            typed: textOnly,
            history: history,
            scope: conversationScope,
            ledger: conversationLedger,
            voiceTurn: voiceTurnSpec,
            speech: speech,
            audio: audio,
            confirmation: confirmationGate,
            host: TurnChainBuilder.HostStages(
                turnStart: turnStart,
                assistantResponse: assistantResponseObserver,
                dispatch: dispatchSink,
                spokenText: spokenTextObserver),
            onTurnTiming: { record, bargeInStopMs in
                Telemetry.shared.turn(record, bargeInStopMs: bargeInStopMs)
            },
            trace: { AppModel.trace($0) })
        var processors: [any FrameProcessor] = []
        processors.reserveCapacity(chain.stages.count)
        for (name, processor) in chain.stages {
            processors.append(processor)
            if let observer = tap?(name) { processors.append(observer) }
        }

        return Built(pipeline: await Pipeline(processors: processors), history: history, credential: credential,
                     hasPendingQuestion: { [weak confirmationGate] in
                         await confirmationGate?.hasPendingQuestion ?? false
                     }, speaker: chain.speaker)
    }

    /// The history store rides along: a lookup's answer arrives outside any turn and must go to the same store.
    struct Built {
        let pipeline: Pipeline
        let history: ConversationHistoryStore
        let credential: VoiceCredential
        let hasPendingQuestion: @Sendable () async -> Bool
        let speaker: SpeakerSink
    }
}

/// Bicycle reads `x-bicycle-voice` to add that voice's cue guide and never forwards it.
struct BicycleVoiceHeaderSender: VoiceStreaming {
    static let header = "x-bicycle-voice"

    let base: any VoiceStreaming
    let voice: String

    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        base.stream(voiced(request))
    }

    func stream(_ request: HTTPRequest, spoken: SpokenReplyContext?) -> AsyncThrowingStream<String, Error> {
        base.stream(voiced(request), spoken: spoken)
    }

    private func voiced(_ request: HTTPRequest) -> HTTPRequest {
        var copy = request
        copy.setValue(voice, forHTTPHeaderField: Self.header)
        return copy
    }
}

private actor AssistantResponseObserver: FrameProcessor {
    private let emit: @Sendable (VoicePipelineFactory.AssistantResponseEvent) async -> Void

    init(emit: @escaping @Sendable (VoicePipelineFactory.AssistantResponseEvent) async -> Void) {
        self.emit = emit
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is LLMResponseStartFrame:
            await emit(.started)
        case let text as LLMTextFrame:
            await emit(.delta(text.delta))
        case is LLMResponseEndFrame:
            await emit(.generationEnded)
        case is TTSStoppedFrame:
            await emit(.committed)
        default:
            break
        }
        return .pass
    }
}

/// Separate from the debug tap: the dispatch-sheet rule must stay active when Debug mode is off.
private actor SpokenTextObserver: FrameProcessor {
    private let onSpeechStarted: (@Sendable (String) async -> Void)?

    init(onSpeechStarted: (@Sendable (String) async -> Void)?) {
        self.onSpeechStarted = onSpeechStarted
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        if let spoken = frame as? SpeechStartedFrame {
            await onSpeechStarted?(spoken.text)
        }
        return .pass
    }
}

// MARK: - ContinuousAudioCapturing

/// Continuous capture seam; `AudioCapturing` is the push-to-talk shape. Lets a flow check drive a WAV without a microphone.
protocol ContinuousAudioCapturing: Sendable {
    func startContinuousCapture(
        onChunk: @escaping @Sendable (CapturedAudio) -> Void,
        onFatalError: @escaping @Sendable (String) -> Void
    ) throws
    func stopContinuousCapture()
}

extension MicrophoneCapture: ContinuousAudioCapturing {}

/// Lets the non-throwing context closure survive a failed disk read. `snapshot` runs on any thread, hence the lock.
private final class ContextCache: @unchecked Sendable {
    private let lock = NSLock()
    private var current: VoiceContext.Assembled

    init(_ initial: VoiceContext.Assembled) {
        current = initial
    }

    /// Fixed for the conversation: it sits above the cache boundary, and swapping it would invalidate the prefix.
    var conversationSummary: String?

    /// Fixed for the conversation, above the cache boundary like the summary.
    var currentState: CurrentState?

    var boardID: UUID?

    /// Fixed for the conversation: they sit in the cached prefix.
    var userKeywords: [String] = []

    /// Read on every refresh, below the cache boundary.
    var indexingInProgress: (@Sendable (UUID) -> Bool)?

    func snapshot(refreshing voiceContext: VoiceContext, sessionID: String,
                  inFlight: String? = nil, canvas: String? = nil,
                  sketchSelection: [SketchSelection] = [],
                  turnImageLines: [String] = [],
                  pastedItems: [PastedItem] = [],
                  pastedItem: PastedItem? = nil,
                  recentUserDrawing: [String]? = nil,
                  boardContext: BoardContext? = nil,
                  guide: String? = nil) -> VoiceContext.Assembled {
        if let fresh = try? voiceContext.assemble(sessionID: sessionID, conversationSummary: conversationSummary,
                                                  currentState: currentState,
                                                  inFlight: inFlight, canvas: canvas,
                                                  sketchSelection: sketchSelection,
                                                  turnImageLines: turnImageLines,
                                                  pastedItems: pastedItems,
                                                  pastedItem: pastedItem,
                                                  recentUserDrawing: recentUserDrawing,
                                                  boardID: boardID,
                                                  userKeywords: userKeywords,
                                                  boardContext: boardContext,
                                                  indexingInProgress: boardID.map {
                                                      indexingInProgress?($0) ?? false
                                                  } ?? false,
                                                  guide: guide,
                                                  teachingDepth: AppSettings.teachingDepthLine) {
            lock.lock()
            current = fresh
            lock.unlock()
        }
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

/// What the turn's context read found: the assembly and the `llm context` trace counts.
struct TurnContextRead: Sendable {
    let assembled: VoiceContext.Assembled
    let canvasCharacters: Int
    let drawingSentences: Int
    let sketchNodes: Int
    var laserStrokes: Int? = nil
    var laserTargets: Int = 0
    var laserConfident = false
    var laserImageSent = false
    var laserFallback: String? = nil
    var laserLines: [String] = []
    let pastedItems: Int
    let pastedCharacters: Int
    var pastedContent: [String] = []
    let inFlightCharacters: Int
    var boardDocument: DocumentSource? = nil
}

// MARK: - VoiceActivityClassifying

extension LiveSileroVAD: VoiceActivityClassifying {}

// MARK: - MicrophoneSource

/// Head of the chain over `MicrophoneCapture`'s continuous mode (AEC and format recovery live there).
/// The tap callback yields synchronously into one `.bufferingNewest` stream drained by one long-lived `Task`; never a lock.
/// A chunk in flight across an interruption carries its old-epoch `Push`, which downstream nodes refuse.
actor MicrophoneSource: FrameProcessor {
    /// ≈2 s at 256 ms/chunk, matching `LiveContinuousListener`.
    private static let bufferedChunks = 8

    private let microphone: any ContinuousAudioCapturing

    private var continuation: AsyncStream<CapturedAudio>.Continuation?
    private var consumer: Task<Void, Never>?

    /// `nil` before the first `StartFrame` and after `StopFrame`; `emit` drops chunks then.
    private var currentPush: Push?

    /// `Pipeline.raiseSystem` turns a fatal `ErrorFrame` into `stop()` silently; this tells the caller.
    private let onFatalError: (@Sendable (String) -> Void)?

    private let muted: LiveFlag?

    init(
        microphone: any ContinuousAudioCapturing = MicrophoneCapture(),
        muted: LiveFlag? = nil,
        onFatalError: (@Sendable (String) -> Void)? = nil
    ) {
        self.microphone = microphone
        self.muted = muted
        self.onFatalError = onFatalError
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is StartFrame:
            currentPush = push
            await beginCapture(push: push)
            return .pass

        case is StopFrame:
            endCapture()
            currentPush = nil
            return .pass

        default:
            return .pass
        }
    }

    /// The mic is never restarted by an interruption; only the epoch its output is stamped with changes.
    func interrupted(push: Push) async {
        currentPush = push
    }

    private func beginCapture(push: Push) async {
        guard consumer == nil else { return }

        MicChainDiag.note("pipe_buffer=\(Self.bufferedChunks) chunks, newest kept (oldest dropped when full)")
        let (stream, continuation) = AsyncStream.makeStream(
            of: CapturedAudio.self,
            bufferingPolicy: .bufferingNewest(Self.bufferedChunks)
        )
        self.continuation = continuation

        consumer = Task { [weak self] in
            for await chunk in stream {
                guard let self else { break }
                await self.emit(chunk)
            }
        }

        do {
            try microphone.startContinuousCapture(
                onChunk: { chunk in
                    // Realtime tap thread: synchronous, non-blocking, non-actor-isolated.
                    let result = continuation.yield(chunk)
                    var dropped = false
                    if case .dropped = result { dropped = true }
                    MicChainDiag.pipeYield(samples: chunk.samples.count, dropped: dropped)
                },
                onFatalError: { [weak self] message in
                    // Rare device-change failure, so one `Task` here is fine.
                    Task { await self?.reportFatal(message) }
                }
            )
        } catch {
            continuation.finish()
            consumer?.cancel()
            consumer = nil
            self.continuation = nil
            // The start watchdog already failed this call; reporting here would fail the next call instead.
            if case MicrophoneCapture.CaptureError.startAbandoned = error {
                MicChainDiag.note("capture start abandoned: its call already ended")
                return
            }
            let report = "[canvas voice] MicrophoneSource: could not start continuous capture — "
                + "\(error.localizedDescription)\n"
            FileHandle.standardError.write(Data(report.utf8))
            Telemetry.shared.error(.audio, "mic_start_failed")
            onFatalError?(error.localizedDescription)
            await push(ErrorFrame(message: error.localizedDescription, fatal: true))
        }
    }

    private func endCapture() {
        microphone.stopContinuousCapture()
        continuation?.finish()
        continuation = nil
        consumer?.cancel()
        consumer = nil
    }

    private func emit(_ chunk: CapturedAudio) async {
        MicChainDiag.pipeEmitted(samples: chunk.samples.count)
        guard let currentPush else { return }
        // Zeros at the same rate: nothing downstream hears speech, and the ASR socket does not time out.
        if muted?.value == true {
            let silence = CapturedAudio(
                samples: [Float](repeating: 0, count: chunk.samples.count),
                sampleRate: chunk.sampleRate)
            await currentPush(AudioFrame(audio: silence))
            return
        }
        await currentPush(AudioFrame(audio: chunk))
    }

    private func reportFatal(_ message: String) async {
        endCapture()
        let report = "[canvas voice] MicrophoneSource: lost the microphone — \(message)\n"
        FileHandle.standardError.write(Data(report.utf8))
        Telemetry.shared.error(.audio, "mic_lost")
        // Before the `currentPush` guard: after a `StopFrame` the out-of-band report is the only way to tell the user.
        onFatalError?(message)
        guard let currentPush else { return }
        await currentPush(ErrorFrame(message: message, fatal: true))
    }
}

private final class PrefixHashBox: @unchecked Sendable {
    var value: String?
}

private final class AssembledContextBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: VoiceContext.Assembled?
    var value: VoiceContext.Assembled? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}


/// The scheduler's callback is built before the history store it needs.
private final class LiveSummaryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: LiveSummary?
    var value: LiveSummary? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// A spoken turn heard and not answered when its conversation ended; the next pipeline on the scope asks it once.
enum LostSpokenTurn {
    struct Carried: Sendable {
        let scope: ConversationScope
        let text: String
        let at: Date
    }

    static let maximumAge: TimeInterval = 180

    static let missedLine = "I missed your last question. Could you ask it again?"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var carried: Carried?

    static func noteIfUnanswered(history: ConversationHistoryStore, scope: ConversationScope,
                                 reason: String) async {
        guard let text = await history.unansweredSpokenTurn else { return }
        store(Carried(scope: scope, text: text, at: Date()))
        Trace.line("turn unanswered at session end board=\(boardTag(scope)) reason=\(reason) chars=\(text.count)")
    }

    /// Left out only when it is the newest turn and has the carried words.
    static func turnsWithoutCarried(_ turns: [ConversationMessage],
                                    scope: ConversationScope) -> [ConversationMessage]? {
        guard let carried = peek(scope: scope), let last = turns.last, last.role == .user,
              last.text.trimmingCharacters(in: .whitespacesAndNewlines) == carried.text else { return nil }
        return Array(turns.dropLast())
    }

    static func take(scope: ConversationScope) -> Carried? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = carried, found.scope == scope else { return nil }
        carried = nil
        guard Date().timeIntervalSince(found.at) <= maximumAge else {
            Trace.line("turn resend skipped after session restart board=\(boardTag(scope))"
                       + " reason=too_old age_s=\(Int(Date().timeIntervalSince(found.at)))")
            return nil
        }
        return found
    }

    /// Synchronous, so the lock is never held across a suspension.
    private static func store(_ turn: Carried) {
        lock.lock()
        defer { lock.unlock() }
        carried = turn
    }

    private static func peek(scope: ConversationScope) -> Carried? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = carried, found.scope == scope,
              Date().timeIntervalSince(found.at) <= maximumAge else { return nil }
        return found
    }

    static func boardTag(_ scope: ConversationScope) -> String {
        scope.boardID.map { String($0.uuidString.prefix(8)).lowercased() } ?? "session"
    }
}
