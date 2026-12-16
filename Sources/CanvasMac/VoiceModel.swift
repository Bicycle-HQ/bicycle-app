import Base
import Runtime
import KnowledgeBase
import Perceive
import Decide
import Compose
import Stage
import CanvasAssembly
import Work
import AppKit
import EchoKit
import IsolationKit
import AVFoundation
import Foundation
import Observation

/// Kept out of `AppModel`: this owns a microphone, a CoreML model and a network call.
private enum VoiceRouteSetupError: LocalizedError {
    case cursorAgentMissing
    case chatGPTNotConnected

    var errorDescription: String? {
        switch self {
        case .cursorAgentMissing:
            return "cursor-agent was not found. Install the Cursor CLI or set Thinking to another route."
        case .chatGPTNotConnected:
            return "ChatGPT is not connected for the voice route. Connect it in Settings or choose another route."
        }
    }
}

@MainActor
@Observable
final class VoiceModel {

    enum Phase: Equatable {
        case unavailable(String)
        case preparing(String)
        case ready
        case listening
        case thinking
        case answered(String)
        case dispatched(brief: String, spoken: String)
        case continuingExistingResearch(brief: String)
        /// The answer arrives later as an announcement, not as a phase change.
        case lookingUp(brief: String)
        case failed(String)
        /// Canvas dropped the turn itself. Not `.failed` (nothing for the person to act on) and not `.answered`.
        case dropped(String)

        var canListen: Bool {
            switch self {
            case .ready, .answered, .dispatched, .continuingExistingResearch, .lookingUp, .failed,
                 .dropped:
                return true
            case .unavailable, .preparing, .listening, .thinking: return false
            }
        }
    }

    /// Shown, never spoken. Phrased as Canvas's judgement because it is sometimes wrong.
    static let notARequestLine = "That didn't sound like a request, so I left it."

    private(set) var phase: Phase = .preparing("Starting…")

    private(set) var transcript: String = ""

    /// Driven from `speechQueue.isSpeaking`, not set by whichever call enqueues, so auto-speech and Speak replay both count.
    private(set) var isSpeaking = false

    /// `SpeechQueue` drains on its own task with no notification, so this polls every 100 ms.
    private var speechStatusTask: Task<Void, Never>?

    /// Surfaced: an answer from an empty fact store is a guess.
    private(set) var answeringWithoutFacts = false

    /// One engine for mic and players so voice processing can cancel the reply it hears. Static because stored properties below are built from it.
    private static let audioEngine = SharedAudioEngine()
    private let microphone = MicrophoneCapture(sharedEngine: VoiceModel.audioEngine)
    /// Read by `MicrophoneSource` on every chunk; `toggleMute()` also sets `conversation.isMicMuted`.
    private let micMuteFlag = LiveFlag()
    /// A click-started call holds the mic shut until Bicycle speaks, so the room is not heard first. Released at the first `.speaking`, after `micHoldLimit`, or at the end.
    private(set) var micHeldUntilSpeech = false
    @ObservationIgnored private var micHoldRelease: Task<Void, Never>?
    private static let micHoldLimit: Duration = .seconds(20)

    func holdMicUntilSpeech() {
        micHeldUntilSpeech = true
        micMuteFlag.set(true)
        trace("mic held until speech")
        micHoldRelease?.cancel()
        micHoldRelease = Task { @MainActor [weak self] in
            try? await Task.sleep(for: VoiceModel.micHoldLimit)
            guard !Task.isCancelled else { return }
            self?.releaseMicHold(reason: "limit")
        }
    }

    private func releaseMicHold(reason: String) {
        guard micHeldUntilSpeech else { return }
        micHeldUntilSpeech = false
        micHoldRelease?.cancel()
        micHoldRelease = nil
        micMuteFlag.set(wisprMode || conversation.isMicMuted)
        trace("mic hold released reason=\(reason)")
    }
    @ObservationIgnored private var voiceSampleRecording: VoiceSampleBox?
    /// A `var`: `rebuildTranscriber()` swaps it when the ASR setting changes.
    private var transcriber: any SpeechTranscribing
    /// Nemotron's chunk choice selects a different model variant, so a same-kind recogniser must still be rebuilt.
    private var transcriberConfiguration: TranscriberConfiguration
    /// Read live by `decorateStatus` so it is right right after a model switch.
    private var currentModelDisplayName = ""
    private let onStatus: @Sendable (String) -> Void

    private struct TranscriberConfiguration: Equatable {
        let model: ASRModelChoice
        let streamingChunkSize: StreamingChunkSizeChoice
        let nemotronChunkSize: NemotronChunkSizeChoice
        let nemotronLanguage: NemotronLanguageChoice
        let placement: ASRPlacementChoice

        init(_ tuning: VoiceTuningSettings) {
            model = tuning.asrModel
            streamingChunkSize = tuning.streamingChunkSize
            nemotronChunkSize = tuning.nemotronChunkSize
            nemotronLanguage = tuning.nemotronLanguage
            placement = tuning.asrPlacement
        }
    }
    /// Per chunk: the system voice or PocketTTS. Replies are already chunked, so buffered PocketTTS costs one chunk; an unready PocketTTS falls back to the system voice, never silence.
    private let systemPlayer = SystemUtterancePlayer()
    private let pocketPlayer = PocketTtsUtterancePlayer(sharedEngine: VoiceModel.audioEngine)
    private let bicyclePlayer = BicycleCloudUtterancePlayer(sharedEngine: VoiceModel.audioEngine)
    private let speechPlayer: FallbackUtterancePlayer
    private let speechQueue: SpeechQueue
    /// The one door for speech; nothing here calls `speechQueue.enqueue` directly.
    private let speaker: QueueSpeaker

    /// Holds announcements that land mid-turn until the next gap.
    private var announcer = CompletionAnnouncer()
    private let sender = URLSessionSender()

    /// Thread-safe mirror of `voiceTuning.ttsEngine`: `play` runs off the main actor on every chunk. Synced at init and `reloadVoiceTuning()`.
    private let ttsEngineBox: EngineChoiceBox

    /// nil means conversations are not remembered.
    var conversationLedger: (any ConversationLedger & TurnIDReading)?
    /// nil is the file backend.
    var memoryStore: (any WorkingMemoryStore)?
    /// nil means no board retrieval.
    var boardRetrieval: BoardRetrievalService?
    var indexingInProgress: (@Sendable (UUID) -> Bool)?
    /// The repository's base refreshes wait while Talk is open.
    var onTalkChanged: ((_ repoPath: String, _ open: Bool) -> Void)?
    private var talkRepoPath: String?
    /// Lets `SessionManager` name an auto-named board. The `Bool` is whether the turn is the voice agent's reply.
    var onTurnRecorded: (@MainActor (ConversationScope, Bool) -> Void)?
    /// Fired on every speech cut (barge-in, Stop speaking, conversation end): `interrupt()` skips `onPlayed`, so a held loop would never hear its narration end.
    var onSpeechCut: (@MainActor (LoopIsland.HoldReason) -> Void)?
    var resolveConversationScope: ((AgentSession) -> ConversationScope)?
    var boardName: ((UUID) -> String?)?
    /// The person's real boards, for the shared engine.
    var boardStorage: MacBoardStorage?
    /// The boards' own run machinery, for the shared engine.
    var boardRuns: MacBoardRunHost?
    /// Posts a notification about a board: `(boardID, title, body)`.
    var notifyPerson: (@MainActor (UUID, SessionNotification.Kind, String, String) -> Void)?
    var activeBoardID: (@MainActor () -> UUID?)?
    var resolveRecognitionKeywords: ((ConversationScope) -> [String])?

    var inFlightSummary: (@MainActor (AgentSession) -> String?)?

    /// Parked in a box with the in-flight block so the LLM path can read it synchronously.
    var recentlyFinishedTask: (@MainActor (AgentSession) -> UUID?)?
    private let recentFinishBox = TaskIDBox()

    /// nil only in harnesses, where drawing is off.
    var canvasRegistry: CanvasCoordinatorRegistry?

    /// The board's one builder of a brief's board half (`SessionManager.agentBriefBoard`); nil in harnesses.
    var agentBriefBoard: (@MainActor @Sendable (_ boardID: UUID?, _ islandID: String?, _ notepad: Bool) -> TaskBrief.Board)?

    var boardContextProvider: BoardContextProvider?

    /// nil in harnesses: the pipeline keeps `EmptyBoardStateProvider` and `NoPlanStaging`.
    var boardStateProvider: ((UUID?) -> any BoardStateProvider)?
    var guidePrompt: (@Sendable (UUID) -> String?)?
    /// The guide tour keeps its call while it shows another board. True keeps the conversation.
    var keepsConversationOnSelection: (@MainActor (String?) -> Bool)?
    var holdsIdleClock: (@MainActor () -> Bool)?
    /// While work is pending, the no-speech limit is `pendingWorkIdleSeconds`.
    var pendingWorkReason: (@MainActor () -> String?)?
    /// A hard cap, so a call with a stuck run still ends.
    static let pendingWorkIdleSeconds: TimeInterval = 300
    var revealAnchor: (@MainActor (_ boardID: UUID, _ islandID: String, _ anchor: String) -> Void)?
    var guideIdleClick: (@MainActor (String, String) async -> Bool)?
    var planStaging: ((UUID?) -> any PlanStaging)?

    var walkSpeaker: any Speaker { speaker }

    /// `LLMProcessor.context` is a synchronous closure that cannot hop to the main actor, so the block is computed here on each state change and read from the box.
    private let inFlightBox = InFlightBox()

    private let routeQuestionBox = FlagBox()
    var routeQuestionHeld: Bool {
        get { routeQuestionBox.value }
        set { routeQuestionBox.value = newValue }
    }

    /// A plain yes on this board answers the waiting dispatch sheet.
    private let dispatchSheetBox = ScopeBox()
    var dispatchSheetScope: ConversationScope? {
        get { dispatchSheetBox.value }
        set { dispatchSheetBox.value = newValue }
    }

    // MARK: Typed turns

    private let typedTurns = TypedTurns()
    /// The shared engine; it runs only boards a remote device holds. Started by the first remote event.
    @ObservationIgnored private var sharedCore: SharedCoreTypedLane?
    /// Boards a remote device holds, mirrored from the engine's holder state; the board shows Take back.
    private(set) var heldElsewhere: Set<UUID> = []
    private var hasConversation: Bool { pipeline != nil }

    /// Local typing and Talk are refused on a board a remote device holds, so its turns have one writer.
    private func heldByRemote(_ session: AgentSession) -> Bool {
        guard let boardID = (resolveConversationScope?(session) ?? .session(id: session.sessionID)).boardID else {
            return false
        }
        return heldElsewhere.contains(boardID)
    }
    /// Separate from `inFlightBox`, which follows the live conversation.
    private let typedInFlightBox = InFlightBox()
    /// The transcript reloads on it, so text-only turns appear without a live conversation.
    private(set) var transcriptRevision = 0
    func noteTranscriptChanged() { transcriptRevision += 1 }
    private(set) var typedTurnFailure: (scope: ConversationScope, message: String)?

    private var conversationSession: AgentSession?

    private var conversationScope: ConversationScope?

    /// Set when PocketTTS was chosen but not ready and the system voice spoke instead.
    private(set) var speechEngineNotice: String?

    /// Cached and refreshed by `reloadVoiceTuning()`, so settings apply live when Settings closes.
    private(set) var voiceTuning: VoiceTuningSettings = AppSettings.current

    private var lastReply: String = ""

    /// The answer does not come back through this closure; it arrives later via `announceLookup`.
    var lookupDispatcher: (@MainActor @Sendable (
        AgentSession, ConfirmedBrief, LookupVerb
    ) async throws -> VoiceDispatchDisposition)?
    /// The `Bool` is `quietTurn`: the model said nothing, so `AppModel` owes a line naming what it stopped.
    var backgroundTaskCanceller: (@MainActor @Sendable (AgentSession, String, Bool, UUID?) async throws -> Void)?

    var recallDispatcher: (@MainActor @Sendable (AgentSession, String) async -> UUID?)?
    var recallCanceller: (@MainActor @Sendable (UUID) async -> Bool)?

    var backgroundTaskRerouter: (
        @MainActor @Sendable (AgentSession, UUID?, BackgroundRoutePreference, UUID?) async throws -> Void
    )?
    var browserTabOpener: (@MainActor @Sendable (AgentSession, String) async throws -> Void)?
    var browserTabs: (any BrowserTabVoicing)?

    /// Unset, `DispatchSink` traces the request and drops it.
    var islandPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)?
    var whiteboardPresenter: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)?

    /// Named so the closure's type is not ambiguous inside the factory call.
    private static func presenter(
        _ present: (@MainActor @Sendable (AgentSession, PresentationRequest, [ConversationMessage]) async -> Void)?,
        session: AgentSession
    ) -> DispatchSink.Presenter? {
        guard let present else { return nil }
        return { request, turns in await present(session, request, turns) }
    }

    /// Named: inline, the `@Sendable` throwing closure's inference is ambiguous. nil without a writer or a board.
    private static func signalWriter(
        _ record: (@Sendable (ComprehensionSignal, Anchor, UUID) throws -> Void)?,
        boardID: UUID?
    ) -> (@Sendable (ComprehensionSignal, Anchor) throws -> Void)? {
        guard let record, let boardID else { return nil }
        return { signal, anchor in try record(signal, anchor, boardID) }
    }

    /// nil with no board.
    private static func priorReader(
        _ read: (@Sendable (UUID) -> ComprehensionCheck.Prior?)?,
        boardID: UUID?
    ) -> (@Sendable () async -> ComprehensionCheck.Prior?)? {
        guard let read, let boardID else { return nil }
        return { read(boardID) }
    }

    /// A closure because the ledger's store is a `Journal`, which `CanvasCore` cannot name.
    var recordComprehensionSignal: (@Sendable (ComprehensionSignal, Anchor, UUID) throws -> Void)?

    /// A closure because `SignalLedger`'s store is a `Journal`, which `CanvasCore` cannot name.
    var latestGuess: (@Sendable (UUID) -> ComprehensionCheck.Prior?)?

    /// Kept so a lookup's answer joins the same history the next turn reads. nil between conversations.
    private var conversationHistory: ConversationHistoryStore?

    // MARK: - Hands-free conversation (M4)

    /// Owned here so the pipeline has one observer, not one per panel.
    private(set) var conversation = ConversationPresentation()

    /// nil unless debug mode was on when this conversation started.
    private(set) var voiceDebug: VoiceDebugSnapshot?

    private var appTransfers: [VoiceDebugSnapshot.Transfer] = []

    private var pipeline: Pipeline?
    @ObservationIgnored private var speakerNode: SpeakerSink?

    private var scenarioMicrophone: (any ContinuousAudioCapturing)? {
        #if DEBUG
        return ScenarioHooks.microphone
        #else
        return nil
        #endif
    }
    private var statesTask: Task<Void, Never>?
    /// Bumped per released conversation, so a dying pipeline cannot change the state of the one that replaced it.
    private var conversationGeneration = 0
    /// The next start waits for it, so the dying pipeline has released the mic first.
    private var dyingPipelineStop: Task<Void, Never>?
    /// Held so the conversation's end can send `session.end` on its socket.
    private var bicycleTranscriber: BicycleCloudStreamingASR?

    /// Captured at start: the selection can move while a conversation runs.
    private(set) var conversationSessionID: String?

    /// Result phases (`.answered`, `.dispatched`, `.failed`) count as `.ready`.
    var conversationReadiness: ConversationPresentation.Readiness {
        switch phase {
        case let .preparing(message): return .preparing(message)
        case let .unavailable(reason): return .unavailable(reason)
        case .ready, .listening, .thinking, .answered, .dispatched, .continuingExistingResearch,
             .lookingUp, .failed, .dropped: return .ready
        }
    }


    init() {
        // Built from `AppSettings.current`, not `self.voiceTuning`: reading `self` before init completes is rejected.
        let engineBox = EngineChoiceBox(AppSettings.current.ttsEngine)
        ttsEngineBox = engineBox
        let system = systemPlayer
        let pocket = pocketPlayer
        let bicycle = bicyclePlayer
        // No `onFallback` yet: capturing `self` here fails definite initialization. `setOnFallback` below supplies it.
        let player = FallbackUtterancePlayer(
            system: system,
            pocket: pocket,
            bicycle: bicycle,
            engine: { engineBox.read() }
        )
        speechPlayer = player
        speechQueue = SpeechQueue(player: speechPlayer)
        speaker = QueueSpeaker(queue: speechQueue)

        // The model name is read live at call time; the same closure is handed to whichever transcriber is current.
        let box = StatusRelay()
        let onStatus: @Sendable (String) -> Void = { [weak box] message in
            Task { @MainActor in
                guard let model = box?.model else { return }
                model.phase = .preparing(model.decorateStatus(message))
            }
        }
        self.onStatus = onStatus

        // Read directly: calling an `@Observable` accessor counts as using `self` before init completes.
        let initialTuning = AppSettings.current
        let initialChoice = initialTuning.asrModel
        transcriberConfiguration = TranscriberConfiguration(initialTuning)
        currentModelDisplayName = Self.modelDisplayName(for: initialChoice)
        transcriber = Self.makeTranscriber(for: initialTuning, onStatus: onStatus)
        box.model = self
        statusRelay = box

        // Runs for the app's lifetime: a reply can start speaking deep inside the pipeline.
        let queue = speechQueue
        speechStatusTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let speaking = await queue.isSpeaking
                let changed = speaking != self.isSpeaking
                self.isSpeaking = speaking
                // App speech counts as activity for the idle clock.
                let playing = queue.isPlayingNow
                if playing != self.speakerPlaying {
                    self.speakerPlayingChanged(playing)
                } else if changed {
                    self.restartIdleWatchdog(for: self.conversation.state)
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        // Every stored property is assigned by now, so capturing `self` is legal.
        player.setOnFallback { [weak self] message in
            Task { @MainActor in self?.speechEngineNotice = message }
        }

        // Presentation only; history is untouched.
        speaker.observeLines { [weak self] event in
            Task { @MainActor in self?.spokenLineEvent(event) }
        }

        // An engine stop under a reply leaves it with no output and no finish; cut it like Stop so the pipeline listens again.
        _ = Self.audioEngine.observe { [weak self] change in
            Task { @MainActor in await self?.audioEngineChanged(change) }
        }
    }

    private func audioEngineChanged(_ change: SharedAudioEngine.Change) async {
        guard await speechQueue.isSpeaking else { return }
        FileHandle.standardError.write(Data(
            "[canvas voice] audio engine \(change == .replaced ? "replaced" : "reconfigured") mid-reply; cutting the reply\n".utf8))
        stopSpeaking()
    }

    // No deinit cancellation: a `@MainActor` deinit cannot read isolated state, and `VoiceModel` lives for the whole process.

    /// The closure holds it weakly and must exist before `self` is fully initialised.
    private var statusRelay: StatusRelay?

    final class StatusRelay: @unchecked Sendable {
        weak var model: VoiceModel?
    }

    /// Loading and permission show everywhere; a result belongs only to its session. No result is attributed any more, so every session sees the unattributed answer.
    func phase(for sessionID: String) -> Phase {
        switch phase {
        case .unavailable, .preparing:
            return phase
        case .ready, .listening, .thinking, .answered, .dispatched, .continuingExistingResearch,
             .lookingUp, .failed, .dropped:
            // Not `.ready`: an enabled control that silently does nothing reads as broken.
            return phase.canListen ? .ready : .preparing("Busy in another session")
        }
    }

    func transcript(for sessionID: String) -> String { "" }

    func answeringWithoutFacts(for sessionID: String) -> Bool { false }

    /// Not lazy: first-run ANE compilation takes minutes and must not happen mid-speech.
    func prepare() async {
        // The microphone is asked at the first conversation, not here.

        await rebuildTranscriber()
        // Set directly: `onStatus` is asynchronous.
        phase = .preparing(decorateStatus("Loading…"))

        do {
            try await transcriber.prepare()
            phase = .ready
        } catch {
            phase = .unavailable("\(currentModelDisplayName) unavailable — \(describe(error))")
        }
    }

    /// A fresh instance only when the model or model-backed settings changed; a Nemotron chunk choice is a different bundle.
    private func rebuildTranscriber() async {
        let tuning = voiceTuning
        let choice = tuning.asrModel
        let desiredConfiguration = TranscriberConfiguration(tuning)
        currentModelDisplayName = Self.modelDisplayName(for: choice)

        if desiredConfiguration != transcriberConfiguration {
            transcriberConfiguration = desiredConfiguration
            transcriber = Self.makeTranscriber(for: tuning, onStatus: onStatus)
        }

        let speechSettings = SpeechModelSettingsStore().load()
        switch transcriber {
        case let parakeet as ParakeetTranscriber:
            await parakeet.use(speechSettings)
        case let eou as EouTranscriber:
            let custom: URL? = speechSettings.selectedID == SpeechModelCatalog.streamingEou.id
                ? speechSettings.customPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                : nil
            await eou.useCustomDirectory(custom)
        case let nemotron as NemotronTranscriber:
            let custom: URL? = speechSettings.selectedID == SpeechModelCatalog.streamingNemotron.id
                ? speechSettings.customPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
                : nil
            await nemotron.useCustomDirectory(custom)
        default:
            break
        }
    }

    private static func makeTranscriber(
        for tuning: VoiceTuningSettings, onStatus: @escaping @Sendable (String) -> Void
    ) -> any SpeechTranscribing {
        switch tuning.asrModel {
        case .parakeet: return ParakeetTranscriber(onStatus: onStatus)
        case .eou: return EouTranscriber(onStatus: onStatus)
        case .nemotron:
            return NemotronTranscriber(
                chunkSize: tuning.nemotronChunkSize,
                language: tuning.nemotronLanguage,
                placement: tuning.asrPlacement,
                onStatus: onStatus)
        case .bicycleCloud: return BicycleCloudDictationTranscriber()
        }
    }

    private static func modelDisplayName(for choice: ASRModelChoice) -> String {
        switch choice {
        case .eou: return choice.displayName
        case .parakeet: return SpeechModelSettingsStore().load().resolvedModel.displayName
        case .nemotron, .bicycleCloud: return choice.displayName
        }
    }

    private func decorateStatus(_ message: String) -> String {
        currentModelDisplayName.isEmpty ? message : "\(currentModelDisplayName) — \(message)"
    }

    /// Appends the type when `localizedDescription` is too short to mean anything; also writes to stderr.
    private func describe(_ error: Error) -> String {
        let described = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        let ns = error as NSError
        FileHandle.standardError.write(Data(
            "[canvas voice] \(type(of: error)) — \(described) (domain \(ns.domain), code \(ns.code))\n".utf8
        ))
        guard described.count > 12 else {
            return "\(described.isEmpty ? "Failed" : described) (\(ns.domain) \(ns.code))"
        }
        return described
    }

    /// Called only from `startConversation`: swapping mid-conversation would stop voice processing and drop the mic. A LocalVQE choice that cannot be honoured falls back to `.apple` and says so on stderr.
    private func installEchoCanceller(tuning: VoiceTuningSettings) {
        // The stored value is not rewritten; CANVAS_AEC=localvqe or localvqe-joint still picks the old paths for measurement.
        let choice = EchoCancellerChoice.resolve(setting: tuning.echoCanceller.offeredInSettings)
        let recording = AppSettings.microphoneRecordingActive
        let applePlan = MicrophoneRecorder.Plan(mode: .apple, modelFile: nil, noiseGateDBFS: nil)
        if choice != .localvqeVoxLock, choice != .appleVoxLock, VoxLockModelCache.release() {
            // Switching away frees the isolation sessions on an 8 GB Mac.
            FileHandle.standardError.write(Data(
                "[canvas voice] voice isolation: models released (this conversation does not use them)\n".utf8))
        }
        guard choice != .apple, choice != .appleVoxLock else {
            microphone.useRecording(recording ? applePlan : nil)
            microphone.useEchoCanceller(nil, reference: nil)
            microphone.useIsolator(choice == .appleVoxLock ? makeIsolator() : nil)
            if choice == .appleVoxLock {
                MicChainDiag.stderrAndLog("[canvas voice] echo cancellation: Apple + voice isolation "
                    + "(macOS voice processing ON, no LocalVQE, then VoxLock, \(Self.isolationThreads) threads)")
            }
            pocketPlayer.useEchoReference(nil)
            bicyclePlayer.useEchoReference(nil)
            return
        }
        do {
            let model: LocalVQEEchoCanceller.Model = choice == .localvqeJoint
                ? .echoAndNoiseSuppression
                : .echoOnly
            let canceller = try LocalVQEEchoCanceller(model: model)
            // The gate removes the faint residual LocalVQE leaves when only our reply was playing.
            let gate = LocalVQEEchoCanceller.noiseGateThresholdDBFS
            let gateResult = canceller.setNoiseGate(enabled: true, thresholdDBFS: gate)
            let bus = EchoReferenceBus()
            let mode: MicrophoneRecorder.Plan.Mode = switch choice {
            case .localvqeJoint: .aecNoise
            case .localvqeVoxLock: .aecVoxLock
            default: .aecOnly
            }
            microphone.useRecording(recording ? MicrophoneRecorder.Plan(
                mode: mode,
                modelFile: model.fileName,
                noiseGateDBFS: gateResult == 0 ? gate : nil) : nil)
            microphone.useEchoCanceller(canceller, reference: bus)
            microphone.useIsolator(choice == .localvqeVoxLock ? makeIsolator() : nil)
            pocketPlayer.useEchoReference(bus)
            bicyclePlayer.useEchoReference(bus)
            // The system voice renders outside our engine, so it publishes no reference. Built in steps to stay under the type-checker time limit.
            let gateNote: String = gateResult == 0 ? "" : " FAILED rc=\(gateResult)"
            var line = "[canvas voice] echo cancellation: \(choice.displayName) "
            line += "(\(model.logName)), every mic chunk processed; rendered-output reference "
            line += "from PocketTTS and Bicycle players, none from the system voice; "
            line += "noise gate \(gate) dBFS" + gateNote
            if choice == .localvqeVoxLock {
                line += "; then voice isolation (VoxLock, \(Self.isolationThreads) threads)"
            }
            line += " — macOS voice processing is OFF\n"
            MicChainDiag.stderrAndLog(line)
        } catch {
            microphone.useRecording(recording ? applePlan : nil)
            microphone.useEchoCanceller(nil, reference: nil)
            microphone.useIsolator(nil)
            pocketPlayer.useEchoReference(nil)
            bicyclePlayer.useEchoReference(nil)
            FileHandle.standardError.write(Data(
                ("[canvas voice] echo cancellation: asked for LocalVQE but "
                 + error.localizedDescription
                 + " — falling back to macOS voice processing, so interrupting "
                 + "out loud on the speakers will not work\n").utf8))
            Telemetry.shared.echoCancellerFellBackToSystem()
        }
    }

    /// Measured on an 8 GB M1 (`VoiceCheck voxlock --localvqe`): 1 thread 154 ms per 256 ms chunk, 2 threads 96 ms.
    static let isolationThreads = 2

    /// Passes audio through until models and a voice sample are ready. A failure leaves LocalVQE running alone and is reported.
    private func makeIsolator() -> VoxLockIsolator {
        let input = AVCaptureDevice.default(for: .audio)
        return VoxLockIsolator(
            threads: Self.isolationThreads,
            device: .init(uid: input?.uniqueID, name: input?.localizedName),
            log: { line in MicChainDiag.stderrAndLog(line) },
            onFailure: { reason in
                FileHandle.standardError.write(Data(
                    ("[canvas voice] voice isolation " + reason
                     + " — continuing with echo removal only, so other voices will reach Bicycle\n").utf8))
                Telemetry.shared.voiceIsolationFellBack(code: "voice_isolation_failed")
            })
    }

    // MARK: - Voice sample ("Learn my voice" in Settings)

    enum VoiceSampleRecordingError: LocalizedError {
        case standardProcessing
        case noAudio
        case conversationStarted
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .standardProcessing:
                "The conversation running now uses Standard processing. End it, then try again."
            case .noAudio:
                "No audio arrived from the microphone."
            case .conversationStarted:
                "Recording stopped because a conversation started."
            case let .failed(detail):
                "Could not record: \(detail)"
            }
        }
    }

    /// Uses the same mic and LocalVQE path as a conversation, so the sample matches what isolation compares against. `level` is each chunk's RMS, 0 to 1.
    func recordVoiceSample(
        seconds: Double, level: @escaping @Sendable (Float) -> Void
    ) async throws -> [Float] {
        guard voiceSampleRecording == nil else { throw VoiceSampleRecordingError.failed("a recording is already running") }
        let box = VoiceSampleBox(need: Int(seconds * 16_000), level: level)
        voiceSampleRecording = box
        // What this recording installed, and only that, is taken out again.
        var ownCanceller: LocalVQEEchoCanceller?
        defer {
            voiceSampleRecording = nil
            box.markCleanedUp()
        }
        if !microphone.hasEchoPath {
            guard conversationSessionID == nil else { throw VoiceSampleRecordingError.standardProcessing }
            do {
                let canceller = try LocalVQEEchoCanceller(model: .echoOnly)
                canceller.setNoiseGate(enabled: true, thresholdDBFS: LocalVQEEchoCanceller.noiseGateThresholdDBFS)
                microphone.useRecording(nil)
                microphone.useIsolator(nil)
                microphone.useEchoCanceller(canceller, reference: EchoReferenceBus())
                ownCanceller = canceller
                try microphone.startContinuousCapture(onChunk: { _ in }, onFatalError: { box.finish(.failure(.failed($0))) })
            } catch {
                if let ownCanceller { microphone.removeEchoCanceller(ifIs: ownCanceller) }
                throw VoiceSampleRecordingError.failed(error.localizedDescription)
            }
            FileHandle.standardError.write(Data(
                "[canvas voice] voice sample: recording \(Int(seconds)) s through LocalVQE v1.4 (capture started for it)\n".utf8))
        } else {
            FileHandle.standardError.write(Data(
                "[canvas voice] voice sample: recording \(Int(seconds)) s from the running conversation\n".utf8))
        }
        microphone.useVoiceSampleTap { box.append($0) }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(seconds + 4))
            box.finish(.failure(.noAudio))
        }
        let result = await box.wait()
        timeout.cancel()
        microphone.useVoiceSampleTap(nil)
        // `startConversation` waits for this cleanup, so the capture stopped here is still the recording's.
        if let ownCanceller {
            microphone.stopContinuousCapture()
            microphone.removeEchoCanceller(ifIs: ownCanceller)
        }
        if case .failure(.conversationStarted) = result {
            FileHandle.standardError.write(Data(
                "[canvas voice] voice sample: recording stopped because a conversation started\n".utf8))
        }
        return try result.get()
    }

    /// Called by `startConversation` before it installs its own canceller.
    private func cancelVoiceSampleRecording() async {
        guard let box = voiceSampleRecording else { return }
        box.finish(.failure(.conversationStarted))
        await box.waitCleanedUp()
    }

    /// Called when Settings closes. Re-reads `voiceTuning` first so `prepare()` sees the new `asrModel`.
    func reloadSelectedModel() async {
        voiceTuning = AppSettings.current
        if case .ready = phase { phase = .preparing("Loading speech models…") }
        await prepare()
    }

    /// Called when Settings closes. `reloadSelectedModel()` handles a changed `asrModel`.
    func reloadVoiceTuning() {
        voiceTuning = AppSettings.current
        ttsEngineBox.set(voiceTuning.ttsEngine)
        pocketPlayer.updateVoice(voiceTuning.ttsVoice)
        // `session.voice` reaches an open Bicycle socket mid-conversation; a no-op without one.
        bicyclePlayer.updateVoice(voiceTuning.ttsVoice)
        // A changed no-speech timeout applies to a conversation already waiting.
        restartIdleWatchdog(for: conversation.state)
        warmSelectedVoice()
    }

    /// Called at launch and when Settings closes: an announcement gets only 0.25 s to become ready, far less than a cold load. A no-op on the system voice.
    func warmSelectedVoice() {
        guard SpeechRoutePolicy.shouldWarm(choice: voiceTuning.ttsEngine) else { return }
        speechPlayer.prepareForAnnouncements()
    }


    // MARK: - Dictation (the hold gesture)
    // Dictation is not a conversation: the words go into the text box to be read before anything is sent.

    private(set) var isDictating = false

    /// - Returns: false when the hands-free pipeline owns the mic or the model is not loaded.
    @discardableResult
    func beginDictation() -> Bool {
        guard !isDictating else { return false }
        // A live conversation owns the mic; a second capture would fail or split the samples.
        guard conversation.status != .live, conversation.status != .starting else {
            AppModel.trace("dictation refused — a conversation already owns the microphone")
            return false
        }
        guard phase.canListen else {
            AppModel.trace("dictation refused — speech is not ready (\(phase))")
            return false
        }
        do {
            try microphone.startCapture()
            isDictating = true
            return true
        } catch {
            AppModel.trace("dictation could not open the microphone — \(describe(error))")
            return false
        }
    }

    func cancelDictation() {
        guard isDictating else { return }
        isDictating = false
        _ = try? microphone.stopCapture()
    }

    func finishDictation() async -> String? {
        guard isDictating else { return nil }
        isDictating = false

        let audio: CapturedAudio
        do {
            audio = try microphone.stopCapture()
        } catch {
            AppModel.trace("dictation capture failed — \(describe(error))")
            return nil
        }

        // Shorter is a slow tap; room tone makes the ASR hallucinate a word.
        guard audio.duration >= 0.25 else {
            AppModel.trace("dictation discarded — only \(String(format: "%.2f", audio.duration))s of audio")
            return nil
        }

        do {
            let text = try await transcriber.transcribe(audio)
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            AppModel.trace("dictation transcribed \(String(format: "%.1f", audio.duration))s → \(trimmed.count) chars")
            return trimmed.isEmpty ? nil : trimmed
        } catch {
            AppModel.trace("dictation transcription failed — \(describe(error))")
            return nil
        }
    }

    /// A replay. Guards on `isSpeaking`, which tracks the queue live, so it refuses while a streamed reply still plays.
    func speakLastReply() async {
        guard !lastReply.isEmpty, !isSpeaking else { return }
        await speaker.start(Utterance(lastReply), as: .reply)
    }

    /// No `isSpeaking` guard: it acknowledges a button press and queues behind whatever plays. On a text-only board the line goes to the transcript.
    func speakAside(for session: AgentSession?, lane: TurnLane? = nil,
                    as kind: SpeechKind = .aside, _ line: String) {
        let speaker = speaker
        // Read now, not in the task: `lineLane` belongs to the call in progress.
        let lane = lane ?? lineLane ?? .spoken
        let scope = session.map { resolveConversationScope?($0) ?? .session(id: $0.sessionID) }
        Task {
            await routeLine(line, kind: .canvasLine, lane: lane, scope: scope) { [weak self] in
                // An aside about a board the person left is not said.
                guard await self?.speaksAbout(scope?.boardID, "aside") ?? true else { return }
                await speaker.start(Utterance(line), as: kind)
            }
        }
    }

    /// In a live reply this is `cutReply()`: cutting only the queue would leave `SpeakerSink` waiting on a close that never comes.
    func stopSpeaking() {
        if isConversationLive, pipeline != nil, conversation.stopCutsReply {
            cutReply()
            return
        }
        interruptSpeechQueue()
    }

    var isReplying: Bool {
        guard let conversationScope else { return isSpeaking }
        return canCutReply(for: conversationScope)
    }

    // MARK: - Wispr mode, in step with a spoken turn
    // Wispr's words arrive as text and skip voice activity, so these move the conversation through hearing and thinking and cut a reply as a barge-in.

    func dictationStarted() async {
        guard isConversationLive else { return }
        if isReplying { await bargeIn() }
        conversation.apply(.hearing(""))
    }

    func dictationAbandoned() {
        guard isConversationLive, conversation.state == .hearing("") else { return }
        conversation.apply(.listening)
    }

    func dictatedTurnArriving() async {
        guard isConversationLive else { return }
        if isReplying { await bargeIn() }
        conversation.apply(.thinking)
    }

    /// Keeps what was heard, holds the board's walks, and drops the reply before the next turn is sent.
    private func bargeIn() async {
        guard let pipeline else { return }
        conversation.commitAssistantResponse()
        onSpeechCut?(.bargeIn)
        await speaker.interrupt()
        await pipeline.interrupt(reason: .bargeIn)
    }

    private func interruptSpeechQueue() {
        Task { await speaker.interrupt() }
        onSpeechCut?(.speechStopped)
    }

    var isMicMuted: Bool { conversation.isMicMuted }

    func canMute(for scope: ConversationScope) -> Bool {
        !wisprMode && isConversationActive(for: scope)
    }

    /// Wispr Flow hears the person: the mic is fed silence and Wispr's words arrive as turns.
    var wisprMode = false {
        didSet {
            guard wisprMode != oldValue else { return }
            micMuteFlag.set(wisprMode || conversation.isMicMuted)
        }
    }

    /// The mic stays open with silence fed in, so no turn starts and the recogniser's socket stays alive. Reset when a conversation starts or ends.
    func toggleMute() {
        guard conversation.status == .live, !wisprMode else { return }
        let muted = !conversation.isMicMuted
        conversation.setMicMuted(muted)
        micMuteFlag.set(muted)
        FileHandle.standardError.write(Data("[canvas voice] mic \(muted ? "muted" : "unmuted")\n".utf8))
    }

    func canCutReply(for scope: ConversationScope) -> Bool {
        guard isConversationLive, conversationScope == scope else { return false }
        switch conversation.state {
        case .thinking, .speaking: return true
        default: return isSpeaking
        }
    }

    /// The queue is cut first so audio stops at once; the pipeline interrupt then cancels the in-flight reply and only the heard prefix is committed.
    func cutReply() {
        TurnLedger.hideGeneration(on: conversationScope?.boardID, reason: "reply_stopped")
        guard isConversationLive, let pipeline else {
            interruptSpeechQueue()
            return
        }
        conversation.commitAssistantResponse()
        onSpeechCut?(.speechStopped)
        let speaker = speaker
        Task {
            await speaker.interrupt()
            await pipeline.interrupt(reason: .replyCut)
        }
    }

    /// Raw speech onset is not enough to commit the row or discard a pending dispatch.
    private func meaningfulBargeIn() {
        conversation.commitAssistantResponse()
        onSpeechCut?(.bargeIn)
    }

    func recordDebugTransfer(_ transfer: VoiceDebugSnapshot.Transfer) {
        guard voiceDebug != nil else { return }
        // Kept here too: the observer replaces the snapshot wholesale on each frame.
        appTransfers.append(transfer)
        if appTransfers.count > 40 {
            appTransfers.removeFirst(appTransfers.count - 40)
        }
        // Read first, then write: reading `voiceDebug` inside its own modify access traps (exclusive access).
        let pipelineTransfers = voiceDebug?.transfers ?? []
        voiceDebug?.transfers = merged(into: pipelineTransfers)
    }

    private func merged(into pipelineTransfers: [VoiceDebugSnapshot.Transfer])
        -> [VoiceDebugSnapshot.Transfer] {
        let recorded = Set(appTransfers.map(\.id))
        return (pipelineTransfers.filter { !recorded.contains($0.id) } + appTransfers)
            .sorted { $0.timestamp < $1.timestamp }
            .suffix(40)
            .map { $0 }
    }

    /// Not observed state: reading it re-renders nothing.
    var replyPlayedSeconds: Double? { speechPlayer.playedReplySeconds }

    private func spokenTextStarted(_ text: String) {
        conversation.markAssistantSpeechStarted(text)
    }

    private func spokenLineEvent(_ event: SpokenLineEvent) {
        switch event {
        case let .started(line, text, owner, sequence):
            Trace.line("caption: line \(line) started owner=\(owner ?? "-") chars=\(text.count)")
            #if DEBUG
            ScenarioHooks.onSpokenLine?(text, owner)
            #endif
            conversation.lineStarted(id: line, text: text, sequence: sequence)
        case let .ended(line, sequence):
            Trace.line("caption: line \(line) ended")
            conversation.lineEnded(id: line, sequence: sequence)
        }
    }

    func isConversationActive(for scope: ConversationScope) -> Bool {
        conversationScope == scope && conversation.status == .live
    }

    private func handleAssistantResponse(_ event: VoicePipelineFactory.AssistantResponseEvent) {
        switch event {
        case .started:
            conversation.beginAssistantResponse()
        case let .delta(delta):
            conversation.appendAssistantDelta(delta)
        case .generationEnded:
            // Only the walk and the person's request move a skill island; a reply naming a section only logs it.
            if let boardID = conversationScope?.boardID,
               let named = PresentationSkillRegistry.shared.anchorNamed(in: conversation.assistantResponse,
                                                                         board: boardID) {
                Trace.line("reply named section island=\(named.islandID) anchor=\(named.anchor) moved=false")
            }
            conversation.endAssistantResponse()
        case .committed:
            conversation.commitAssistantResponse()
            #if DEBUG
            ScenarioHooks.onReplyCommitted?()
            #endif
        }
    }

    // MARK: - Hands-free conversation

    func toggleConversation(session: AgentSession, repoPath: String, function: String = #function,
                            fileID: String = #fileID, line: Int = #line) async {
        switch conversation.status {
        case .idle, .failed:
            await startConversation(session: session, repoPath: repoPath)
        case .live:
            await stopConversation(reason: "user", function: function, fileID: fileID, line: line)
        case .starting, .stopping:
            // The control is disabled here; this stops a queued press starting a second pipeline.
            break
        }
    }

    /// Provisional: normal starts take about 1.1 s from `pipeline_built` to `pipeline_started` (diagrams.log).
    static let captureStartWatchdog: Duration = .seconds(8)

    func startConversation(session: AgentSession, repoPath: String) async {
        guard conversation.status == .idle || conversation.status == .failed else {
            Trace.line("call start skipped status=\(conversation.status)")
            return
        }
        guard !heldByRemote(session) else {
            Trace.line("call start skipped: board held by another device")
            return
        }
        guard case .ready = conversationReadiness else {
            Trace.line("call start skipped: not ready")
            return
        }
        let callStart = ContinuousClock.now
        func stage(_ name: String) {
            let elapsed = ContinuousClock.now - callStart
            let ms = elapsed.components.seconds * 1_000 + elapsed.components.attoseconds / 1_000_000_000_000_000
            Trace.line("call start stage=\(name) ms=\(ms)")
        }
        stage("begin")
        // Asked at first need; "Not now" leaves typing available.
        #if DEBUG
        let needsMicrophone = !ScenarioHooks.isTextMode
        #else
        let needsMicrophone = true
        #endif
        if needsMicrophone {
            guard await PermissionAsks.shared.microphone() else { return }
        }
        stage("microphone_allowed")
        guard conversation.status == .idle || conversation.status == .failed else { return }
        PermissionAsks.shared.voiceConversationStarted()

        conversation.beginStarting(detail: "Preparing voice conversation…")
        micMuteFlag.set(wisprMode || micHeldUntilSpeech)
        conversationSessionID = session.id

        // Read fresh: a conversation is when the choice applies.
        let tuning = AppSettings.current
        voiceTuning = tuning
        ttsEngineBox.set(tuning.ttsEngine)
        conversation.stripsSpeechCues = tuning.usesBicycleVoice && tuning.ttsEngine == .bicycle
            && BicycleCloudVoice.isExpressive(tuning.ttsVoice)
        // A "Learn my voice" recording holds the mic; end it first.
        await cancelVoiceSampleRecording()
        installEchoCanceller(tuning: tuning)
        let asrChoice = VoicePipelineFactory.ASRChoice.fromSettings(tuning)
        let terminalFrameTrace = ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1"
        let debugObserver: VoiceDebugObserver?
        if tuning.debugMode || terminalFrameTrace {
            let observer = VoiceDebugObserver { [weak self] snapshot in
                guard tuning.debugMode else { return }
                Task { @MainActor in
                    guard let self else { return }
                    var merged = snapshot
                    merged.transfers = self.merged(into: snapshot.transfers)
                    self.voiceDebug = merged
                }
            }
            debugObserver = observer
            appTransfers = []
            voiceDebug = tuning.debugMode ? VoiceDebugSnapshot() : nil
            speechPlayer.setOnGeneratedFrame { samples in
                Task { await observer.recordPocketFrame(samples: samples) }
            }
            speechPlayer.setOnPlaybackStarted {
                Task { await observer.recordPocketPlaybackStarted() }
            }
            speechPlayer.setOnPlayedFrame {
                Task { await observer.recordPocketPlayedFrame() }
            }
        } else {
            debugObserver = nil
            appTransfers = []
            voiceDebug = nil
            speechPlayer.setOnGeneratedFrame(nil)
            speechPlayer.setOnPlaybackStarted(nil)
            speechPlayer.setOnPlayedFrame(nil)
        }

        do {
            // Check before spending a cold model load.
            conversation.updateStarting("Checking voice setup…")
            await debugObserver?.recordPreparation("Checking voice route")
            // Same gate as `canTakeTypedTurn`: some routes do not use repo `.env` keys.
            traceVoiceRouteCheck(tuning: tuning, repoPath: repoPath)
            guard canTakeTypedTurn(repoPath: repoPath) else {
                throw voiceRouteSetupError(repoPath: repoPath)
            }

            // Only after the route is known to be configured, so credential failures do not look like a broken speech socket.
            if tuning.ttsEngine == .bicycle {
                let scope = resolveConversationScope?(session) ?? .session(id: session.sessionID)
                let board = scope.boardID?.uuidString ?? "session-\(scope.sessionID)"
                bicyclePlayer.beginConversation(voice: tuning.ttsVoice, board: board)
            }
            VoiceConnectionWarmer.shared.begin(VoiceConnectionWarmup.target(for: tuning))

            // The three model loads are independent; `ParallelModelLoad` runs them at once. The Smart Turn lookup stays first so its failure is immediate.
            let smartTurnModel: URL?
            if tuning.smartTurnEnabled {
                switch BundledSmartTurnModel.locate() {
                case let .found(url):
                    smartTurnModel = url
                case let .missing(searched):
                    throw BundledSmartTurnModelMissing(searched: searched)
                }
            } else {
                smartTurnModel = nil
            }

            // The placement handed to each model, not re-read from settings, so the panel reports what actually applied.
            let recogniserSpec = RecogniserSpec.resolve(
                model: asrChoice.model,
                tuning: voiceTuning,
                nemotronCustomDirectory: VoicePipelineFactory.nemotronCustomDirectory())
            // A board switch ends the conversation, so the next board's keywords reach the next recogniser.
            let recognitionScope = resolveConversationScope?(session) ?? .session(id: session.sessionID)
            let recognitionKeywords = resolveRecognitionKeywords?(recognitionScope) ?? AppSettings.recognitionKeywords
            let projectTerms = VoicePipelineFactory.boardProjectTerms(
                boardID: recognitionScope.boardID, folder: repoPath, memoryStore: memoryStore,
                provider: boardContextProvider)
            var transcriber = VoicePipelineFactory.makeTranscriber(
                recogniserSpec,
                terms: VoiceTranscriptionVocabulary.recognitionTerms(
                    userKeywords: recognitionKeywords, projectTerms: projectTerms))
            #if DEBUG
            if let scripted = ScenarioHooks.transcriber { transcriber = scripted }
            #endif
            let asrLabel: String
            let asrPlacementNote: String
            switch recogniserSpec {
            case let .eou(_, placement):
                asrLabel = "Parakeet EOU 120M"
                switch placement {
                case .neuralEngine: asrPlacementNote = "Neural Engine (cpuAndNeuralEngine)"
                case .scheduler: asrPlacementNote = "Automatic (CoreML picks; GPU on this hardware)"
                }
            case .parakeet:
                asrLabel = "Parakeet 0.6B"
                // This model takes no placement argument; the note says so.
                asrPlacementNote = "FluidAudio default; the recognition placement setting does not apply to this model"
            case let .nemotron(_, _, _, placement):
                asrLabel = "Nemotron 3.5 Streaming 0.6B"
                switch placement {
                case .neuralEngine: asrPlacementNote = "Neural Engine (cpuAndNeuralEngine)"
                case .scheduler: asrPlacementNote = "Automatic (CoreML picks)"
                }
            case .bicycleCloud:
                asrLabel = "Bicycle Cloud"
                asrPlacementNote = "Bicycle Cloud's server; nothing loads on this Mac"
            }

            let ttsEngine = tuning.ttsEngine
            let ttsPlacement = tuning.ttsPlacement
            loadGeneration += 1
            let generation = loadGeneration
            loadsInFlight = [
                .turnDetector: PendingLoad(name: "turn detection", readyLine: "Turn detector ready"),
                .recogniser: PendingLoad(
                    name: asrLabel,
                    readyLine: "ASR ready · \(asrChoice == .englishOnlyFast ? voiceTuning.asrPlacement.displayName : asrChoice == .bicycleCloud ? "Bicycle Cloud" : "FluidAudio default")"),
            ]
            await debugObserver?.recordPreparation("Loading turn detector")
            await debugObserver?.recordPreparation("Loading ASR: \(asrLabel) · \(asrPlacementNote)")
            switch ttsEngine {
            case .pocket:
                loadsInFlight[.synthesis] = PendingLoad(
                    name: "PocketTTS",
                    readyLine: "PocketTTS ready · \(ttsPlacement.displayName)")
                await debugObserver?.recordPreparation(
                    "Loading PocketTTS · \(ttsPlacement.displayName) (\(ttsPlacement.fluidPlacement.rawValue))")
            case .system:
                await debugObserver?.recordPreparation("System voice selected")
            case .bicycle:
                await debugObserver?.recordPreparation("Bicycle Cloud voice selected")
            }
            conversation.updateStarting(Self.loadingDetail(loadsInFlight))
            stage("models_loading")

            let turnDetection = try await ParallelModelLoad.load(
                turnDetector: { try await Self.loadTurnDetection(smartTurnModel: smartTurnModel) },
                recogniser: { [transcriber, asrLabel] in
                    // Timed alone: a cold Neural Engine compile can take 100 s or more.
                    let started = ContinuousClock.now
                    try await transcriber.prepare()
                    let elapsed = ContinuousClock.now - started
                    let milliseconds = Double(elapsed.components.seconds) * 1_000
                        + Double(elapsed.components.attoseconds) / 1e15
                    FileHandle.standardError.write(Data(
                        "[canvas voice] ASR \(asrLabel) ready in \(Int(milliseconds.rounded())) ms\n".utf8))
                },
                synthesis: { [speechPlayer] in
                    guard ttsEngine == .pocket else { return }
                    try await speechPlayer.prepareForConversation()
                },
                onReady: { [weak self] stage in
                    await self?.recordLoadFinished(
                        stage, generation: generation, observer: debugObserver)
                }
            ).0

            stage("models_loaded")
            let vad = turnDetection.vad
            let confirmer = turnDetection.confirmer
            let turnDetectionTier = turnDetection.tier
            let turnTuning = turnDetection.tuning

            conversation.updateStarting("Opening microphone…")
            await debugObserver?.recordPreparation("Building pipeline")

            let scope = resolveConversationScope?(session) ?? .session(id: session.sessionID)
            conversationScope = scope
            conversationSession = session
            Telemetry.shared.conversationStarted(
                folder: repoPath, boardId: scope.boardID,
                boardName: scope.boardID.flatMap { boardName?($0) })
            refreshInFlight()
            // The board's vectors stay in memory until the conversation ends, only while the RAG switch is on.
            if let boardRetrieval, let boardID = scope.boardID, AppSettings.retrievalEnabled {
                Task.detached(priority: .userInitiated) { await boardRetrieval.voiceStarted(boardID: boardID) }
            }
            // Document rescans wait while Talk is open; `releaseConversation` closes it.
            if let boardID = scope.boardID { boardRetrieval?.talkOpened(boardID: boardID) }
            // The text-only pipeline ends first. Only this board's own typed reply is waited for, at most 3 s; other boards keep their ledger open.
            let typedBoard = typedTurns.textScope?.boardID
            let sameBoard = typedBoard != nil && typedBoard == scope.boardID
            let typedWait: TimeInterval = typedTurns.isTurnInFlight ? (sameBoard ? 3 : 0) : 0
            Trace.line("call start typed lane in_flight=\(typedTurns.isTurnInFlight)"
                       + " board=\(typedBoard.map { String($0.uuidString.prefix(8)) } ?? "none")"
                       + " same_board=\(sameBoard) wait_s=\(Int(typedWait))")
            await typedTurns.end(waitingForReplyUpTo: typedWait)
            stage("typed_lane_ended")
            await waitForDyingPipeline()
            stage("old_pipeline_gone")
            let built = try await buildPipeline(
                session: session, repoPath: repoPath, scope: scope,
                recognitionKeywords: recognitionKeywords,
                audio: AudioInputs(asrChoice: asrChoice, vad: vad, confirmer: confirmer,
                                   tier: turnDetectionTier, transcriber: transcriber,
                                   turnTuning: turnTuning, debugObserver: debugObserver,
                                   terminalFrameTrace: terminalFrameTrace))
            pipeline = built.pipeline
            speakerNode = built.speaker
            // From here `releaseConversation` always runs, and says Talk closed.
            talkRepoPath = repoPath
            onTalkChanged?(repoPath, true)
            VoiceConnectionWarmer.shared.confirm(VoiceConnectionWarmup.target(for: built.credential))
            bicycleTranscriber = transcriber as? BicycleCloudStreamingASR
            conversationHistory = built.history
            observe(built.pipeline)
            stage("pipeline_built")
            // A reply on the shared engine blocks the mic's engine replace, so cut it first.
            if microphone.nextCaptureReplacesRunningEngine, await speechQueue.isSpeaking {
                trace("call start: a reply is playing and the microphone replaces the engine; cutting the reply first")
                await speaker.interrupt()
                onSpeechCut?(.speechStopped)
                stage("reply_cut")
            }
            trace("built; starting")
            CaptureStartStage.set("pipeline_start")
            let startingPipeline = built.pipeline
            // Past `captureStartWatchdog` the call fails through `conversationFailed`.
            let watchdog = Task { @MainActor [weak self] () -> Bool in
                try? await Task.sleep(for: Self.captureStartWatchdog)
                guard !Task.isCancelled, let self, self.pipeline === startingPipeline,
                      self.conversation.status == .starting else { return false }
                Trace.line("call start watchdog: microphone not started after "
                           + "\(Self.captureStartWatchdog) stage=\(CaptureStartStage.current); tearing down")
                // A start still waiting on the setup gate must not start capture on this torn-down pipeline.
                let abandoned = self.microphone.abandonPendingContinuousStart()
                Trace.line("call start watchdog: pending microphone start abandoned=\(abandoned ? "yes" : "no")")
                self.conversationFailed("The microphone did not start. Press Talk to try again.")
                return true
            }
            await built.pipeline.start()
            watchdog.cancel()
            if await watchdog.value {
                stage("start_after_watchdog")
                return
            }
            stage("pipeline_started")
            conversation.markLive()
            stage("live")
            GuideTourTap.post("call_start", [:])
            trace("started; status=\(conversation.status)")
            await armOpenSpokenConsent()
            await resendLostTurn(scope: scope)
            await tellUntoldResults()
        } catch {
            stage("failed")
            conversationFailed(describe(error))
        }
    }

    /// Read when the transcript is final, so a question about a paragraph carries it.
    private func anchorSelection(boardID: UUID?) -> @Sendable () -> AnchoredTurnProcessor.Selection? {
        { [canvasRegistry, boardContextProvider] in
            guard let boardID else { return nil }
            if let preview = boardContextProvider?.record(for: boardID).facts.previewSelection {
                return AnchoredTurnProcessor.Selection(islandID: preview.islandID,
                    blockID: preview.locator.isEmpty ? "page" : preview.locator, text: preview.context)
            }
            guard let canvasRegistry,
                  let selected = canvasRegistry.islandSelection(for: boardID) else { return nil }
            return AnchoredTurnProcessor.Selection(islandID: selected.anchor.islandID,
                                                   blockID: selected.anchor.block,
                                                   text: selected.text)
        }
    }

    /// The same dispatch step the Mac's own typed turn builds, for a turn the shared engine runs.
    func boardDispatchStage(session: AgentSession, lane: TurnLane, boardID: UUID,
                            history: any ConversationHistoryReading) -> DispatchSink {
        DispatchSink(
            dispatcher: laneAwareDispatcher(session: session, lane: lane), history: history,
            briefBoard: { [agentBriefBoard] notepad, islandID in
                await agentBriefBoard?(boardID, islandID, notepad) ?? TaskBrief.Board()
            },
            islandPresenter: Self.presenter(islandPresenter, session: session),
            whiteboardPresenter: Self.presenter(whiteboardPresenter, session: session))
    }

    private func laneAwareDispatcher(session: AgentSession, lane: TurnLane) -> SessionDispatchSink {
        let lookUp = lookupDispatcher ?? Self.lookupUnavailable
        Trace.line("dispatch lane dispatcher built lane=\(lane) lookupDispatcher=\(lookupDispatcher == nil ? "nil" : "set")")
        let cancel = backgroundTaskCanceller ?? Self.noBackgroundTaskCanceller
        let reroute = backgroundTaskRerouter ?? Self.noBackgroundTaskRerouter
        let openBrowser = browserTabOpener ?? { _, _ in }
        return SessionDispatchSink(
            session: session,
            lookUp: { [weak self] session, confirmed, verb in
                let op = confirmed.operationID?.uuidString ?? "none"
                guard let self else {
                    Trace.line("dispatch lane lookUp cancelled op=\(op): voice model gone")
                    throw CancellationError()
                }
                Trace.line("dispatch lane lookUp start op=\(op) lane=\(lane) verb=\(verb.rawValue)")
                let disposition = try await self.withLineLane(lane) { try await lookUp(session, confirmed, verb) }
                Trace.line("dispatch lane lookUp done op=\(op) result=\(disposition)")
                return disposition
            },
            cancelBackground: { [weak self] session, target, quiet, operationID in
                guard let self else { throw CancellationError() }
                try await self.withLineLane(lane) { try await cancel(session, target, quiet, operationID) }
            },
            rerouteBackground: { [weak self] session, task, route, operationID in
                guard let self else { throw CancellationError() }
                try await self.withLineLane(lane) { try await reroute(session, task, route, operationID) }
            },
            openBrowser: { [weak self] session, site in
                guard let self else { throw CancellationError() }
                try await self.withLineLane(lane) { try await openBrowser(session, site) }
            }
        )
    }

    /// nil builds a text-only pipeline.
    private struct AudioInputs {
        let asrChoice: VoicePipelineFactory.ASRChoice
        let vad: any VoiceActivityClassifying
        let confirmer: (any TurnConfirming)?
        let tier: TurnDetectionTier
        let transcriber: any StreamingTranscribing
        let turnTuning: TurnDetectionTuning
        let debugObserver: VoiceDebugObserver?
        let terminalFrameTrace: Bool
    }

    /// One builder for both pipelines, so typed and spoken turns get the same route and context.
    private func buildPipeline(
        session: AgentSession, repoPath: String, scope: ConversationScope,
        recognitionKeywords: [String], audio: AudioInputs?,
        ledgerGate: TypedTurns.LedgerGate? = nil
    ) async throws -> VoicePipelineFactory.Built {
        let debugObserver = audio?.debugObserver
        let exhaustiveFrameTrace = ProcessInfo.processInfo.environment["CANVAS_TRACE_FRAMES"] == "1"
        let textOnly = audio == nil
        let replayBoard = textOnly && ChatReplayBoards.shared.isReplaying(scope.boardID) ? scope.boardID : nil
        // A spoken consent reads the next turn as its answer; the typed lane asks in its transcript instead.
        let openSpokenConsent: (@Sendable () async -> ConsentQuestionFrame?)?
        if textOnly {
            openSpokenConsent = nil
        } else {
            openSpokenConsent = { @Sendable [weak self] in await self?.openSpokenConsentFrame() }
        }
        let inFlightBox = textOnly ? typedInFlightBox : self.inFlightBox
        let onAssistantResponse: (@Sendable (VoicePipelineFactory.AssistantResponseEvent) async -> Void)?
        let onSpeechStarted: (@Sendable (String) async -> Void)?
        if textOnly {
            onAssistantResponse = nil
            onSpeechStarted = nil
        } else {
            onAssistantResponse = { [weak self] event in await self?.handleAssistantResponse(event) }
            onSpeechStarted = { [weak self] text in await self?.spokenTextStarted(text) }
        }
        let onTurnRecorded: @MainActor (ConversationScope, Bool) -> Void = { [weak self] scope, replied in
            self?.transcriptRevision += 1
            self?.onTurnRecorded?(scope, replied)
        }
        return try await VoicePipelineFactory.build(
            sessionID: session.id,
            repoPath: repoPath,
            boardName: session.name,
            asrChoice: audio?.asrChoice,
            voiceTuning: voiceTuning,
            // The same instance dictation uses: the one-tap guard is per instance.
            microphone: scenarioMicrophone ?? microphone,
            micMuted: micMuteFlag,
            sender: sender,
            bicycleChain: (session: bicyclePlayer.session, isEnabled: { [ttsEngineBox] in
                ttsEngineBox.read() == .bicycle && DevModeStore.shared.speaksOnServer
            }),
            speechPlayer: speechPlayer,
            speechQueue: speechQueue,
            speaker: speaker,
            dispatcher: laneAwareDispatcher(session: session, lane: textOnly ? .typed : .spoken),
            vad: audio?.vad,
            confirmer: audio?.confirmer,
            turnDetectionTier: audio?.tier ?? .three,
            transcriber: audio?.transcriber,
            turnTuning: audio?.turnTuning ?? TurnDetectionTuning(candidateSilence: 0.9),
            onFatalError: { [weak self, generation = conversationGeneration] message in
                Task { @MainActor in
                    // A stopped pipeline's late error must not end the conversation that replaced it.
                    guard let self, textOnly || self.conversationGeneration == generation else { return }
                    self.conversationFailed(message)
                }
            },
            onBargeIn: { [weak self] in
                Task { @MainActor in
                    self?.meaningfulBargeIn()
                }
            },
            // Speech with no recognised words gets one short line.
            onUnheardSpeech: { [weak self] _ in
                Task { @MainActor in
                    await self?.speakNotice(VoiceModel.notCaughtLine, urgency: .waitForPause)
                }
            },
            // A Clear or Delete closes the gate before the board's rows go.
            conversationLedger: conversationLedger.map { ledger in ledgerGate.map { $0(ledger) } ?? ledger },
            memoryStore: memoryStore,
            boardRetrieval: boardRetrieval,
            indexingInProgress: indexingInProgress,
            recallFallback: recallDispatcher.flatMap { dispatcher in
                recallCanceller.map { canceller in
                    SessionRecallFallback(session: session, dispatch: { [weak self] session, question in
                        guard let self else { return nil }
                        return await self.withLineLane(textOnly ? .typed : .spoken) {
                            await dispatcher(session, question)
                        }
                    }, cancel: canceller)
                }
            },
            conversationScope: scope,
            boardContextProvider: boardContextProvider,
            recognitionKeywords: recognitionKeywords,
            onTurnRecorded: onTurnRecorded,
            inFlight: { [inFlightBox] in inFlightBox.value },
            guide: { [guidePrompt, boardID = scope.boardID] in
                guard let boardID else { return nil }
                let skillBlock = PresentationSkillRegistry.shared.voiceBlock(board: boardID)
                if let skillBlock {
                    let context = PresentationSkillRegistry.shared.boardContext(boardID)
                    Trace.line("presentation-skills: voice block board=\(boardID.uuidString.prefix(8).lowercased())"
                               + " skill=\(context?.skill.tag ?? "none") plan=\(context?.plan == nil ? "no" : "yes")"
                               + " chars=\(skillBlock.count)")
                }
                let twoWayBlock = GeneralPlanStore.shared.voiceBlock(board: boardID)
                let parts = [guidePrompt?(boardID), skillBlock, twoWayBlock]
                    .compactMap { $0 }.filter { !$0.isEmpty }
                return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
            },
            routeQuestionHeld: { [routeQuestionBox] in routeQuestionBox.value },
            boardState: boardStateProvider?(scope.boardID) ?? EmptyBoardStateProvider(),
            staging: planStaging?(scope.boardID) ?? NoPlanStaging(),
            recentlyFinishedTask: { [recentFinishBox] in recentFinishBox.value },
            dispatchSheetScope: { [dispatchSheetBox] in dispatchSheetBox.value },
            // Lock-based and nonisolated, so safe to read here.
            canvas: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return nil }
                return canvasRegistry.summary(for: boardID)
            },
            recentUserDrawing: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return nil }
                return canvasRegistry.narration(for: boardID)
            },
            // Makes "go inside that one" resolve to an id rather than a guess.
            sketchSelection: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return [] }
                return canvasRegistry.sketchSelection(for: boardID)
            },
            laserMarks: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return nil }
                return canvasRegistry.laserMarks(for: boardID)
            },
            briefBoard: { [agentBriefBoard, boardID = scope.boardID] notepad, islandID in
                await agentBriefBoard?(boardID, islandID, notepad) ?? TaskBrief.Board()
            },
            // Read twice per dispatch: for the prompt, and at the gate's mint, where full items are sealed onto the brief.
            pastedItems: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return [] }
                return canvasRegistry.pastedItems(for: boardID)
            },
            // Narrowed to the selected nodes when there are any.
            sketchPlan: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return nil }
                return canvasRegistry.drawnPlan(for: boardID)
            },
            // Read when the transcript is final, so a question about a paragraph carries it.
            selection: anchorSelection(boardID: scope.boardID),
            fireCue: canvasRegistry.map {
                RegistryCueFiring.make(registry: $0, boardID: scope.boardID,
                                       activeBoardID: { [weak self] in self?.activeBoardID?() })
            },
            resetCues: canvasRegistry.map { RegistryCueFiring.makeReset(registry: $0, boardID: scope.boardID) },
            presentIsland: Self.presenter(islandPresenter, session: session),
            presentWhiteboard: Self.presenter(whiteboardPresenter, session: session),
            browserTabs: browserTabs,
            // Stale narration is dropped by age, not on every commit; see `CanvasCoordinatorRegistry.expireNarration`.
            onNarrationConsumed: { [canvasRegistry, boardID = scope.boardID] in
                guard let canvasRegistry, let boardID else { return }
                canvasRegistry.expireNarration(for: boardID)
            },
            // The gate resolves on its own actor; everything the answer touches is main-actor.
            onConsentReply: { [weak self] id, outcome in
                await self?.resolveConsent(id: id, outcome: outcome) ?? .close
            },
            openSpokenConsent: openSpokenConsent,
            onConfirmationTimeout: { [weak self] prompt, reply in
                await self?.presentConfirmationWindow(prompt, reply: reply)
            },
            // Bound here because the gate has no board of its own. Without a board the check runs and leaves no row.
            recordComprehensionSignal: Self.signalWriter(recordComprehensionSignal, boardID: scope.boardID),
            comprehensionPrior: Self.priorReader(latestGuess, boardID: scope.boardID),
            onModelContext: { report in
                guard let debugObserver else { return }
                await debugObserver.recordModelContext(report)
            },
            tap: { stage in
                if replayBoard != nil, stage == "llm" { return ChatReplayPlanTap(boardID: replayBoard) }
                let debugTap: (any FrameProcessor)? = {
                    guard let debugObserver else { return nil }
                    // Full frame logging is opt-in: each tap sits on the live audio path.
                    guard exhaustiveFrameTrace || ["asr", "cue", "chunker"].contains(stage) else { return nil }
                    return debugObserver.tap(at: stage)
                }()
                #if DEBUG
                if !textOnly, let scenarioTap = ScenarioHooks.tap?(stage) {
                    guard let debugTap else { return scenarioTap }
                    return ScenarioTapPair(first: debugTap, second: scenarioTap)
                }
                #endif
                return debugTap
            },
            onAssistantResponse: onAssistantResponse,
            onSpeechStarted: onSpeechStarted,
            textOnly: textOnly
        )
    }

    private func traceVoiceRouteCheck(tuning: VoiceTuningSettings, repoPath: String) {
        let bicycleHost = URL(string: FastMode.baseURL)?.host ?? "?"
        let ready = canTakeTypedTurn(repoPath: repoPath)
        FileHandle.standardError.write(Data(
            """
            [canvas voice] route check usesBicycleVoice=\(tuning.usesBicycleVoice) \
            voiceSpeed=\(tuning.voiceSpeed.rawValue) model=\(tuning.modelChoice.rawValue) \
            tts=\(tuning.ttsEngine.rawValue) bicycleHost=\(bicycleHost) repo=\(repoPath) ready=\(ready)

            """.utf8))
    }

    // MARK: - The three concurrent model loads

    private struct PendingLoad: Sendable {
        let name: String
        let readyLine: String
    }

    /// Main actor only, which makes three concurrent loads reporting into it safe without a lock.
    private var loadsInFlight: [ModelLoadStage: PendingLoad] = [:]

    /// A CoreML load ignores cancellation, so a straggler from a failed start must not land in the new start's list.
    private var loadGeneration = 0

    /// A stage with no entry (the system voice, or a straggler) is silent on purpose.
    private func recordLoadFinished(
        _ stage: ModelLoadStage, generation: Int, observer: VoiceDebugObserver?
    ) async {
        guard generation == loadGeneration else { return }
        guard let finished = loadsInFlight.removeValue(forKey: stage) else { return }
        await observer?.recordPreparation(finished.readyLine)
        guard !loadsInFlight.isEmpty else { return }
        conversation.updateStarting(Self.loadingDetail(loadsInFlight))
    }

    private static func loadingDetail(_ pending: [ModelLoadStage: PendingLoad]) -> String {
        // Stage order, not dictionary order, so the sentence is stable.
        let names = ModelLoadStage.allCases.compactMap { pending[$0]?.name }
        guard let last = names.last else { return "Loading voice models…" }
        guard names.count > 1 else { return "Loading \(last)…" }
        return "Loading \(names.dropLast().joined(separator: ", ")) and \(last)…"
    }

    private struct LoadedTurnDetection: Sendable {
        let vad: any VoiceActivityClassifying
        let confirmer: (any TurnConfirming)?
        let tier: TurnDetectionTier
        let tuning: TurnDetectionTuning
    }

    /// `nonisolated` so the load runs off the main actor, in parallel with the other two.
    private nonisolated static func loadTurnDetection(
        smartTurnModel: URL?
    ) async throws -> LoadedTurnDetection {
        guard let smartTurnModel else {
            return LoadedTurnDetection(
                vad: try await LiveSileroVAD.load(),
                confirmer: nil,
                tier: .three,
                tuning: TurnDetectionTuning(candidateSilence: 0.9))
        }
        // Both together or neither: Smart Turn behind a 900 ms window costs inference and changes nothing.
        let smartTurn = try await SmartTurnVoiceActivity.load(modelPath: smartTurnModel)
        return LoadedTurnDetection(
            vad: smartTurn,
            confirmer: smartTurn,
            tier: .two,
            tuning: TurnDetectionTuning(
                candidateSilence: SmartTurnHold.Tuning().candidateSilence,
                maximumSilence: SmartTurnHold.Tuning().maximumSilence))
    }

    /// Fallback for diagnostics built without an `AppModel`.
    private static func noBackgroundTaskCanceller(
        _ session: AgentSession, _ target: String, _ quietTurn: Bool, _ operationID: UUID?
    ) async throws {
    }

    private static func noBackgroundTaskRerouter(
        _ session: AgentSession, _ task: UUID?, _ route: BackgroundRoutePreference,
        _ operationID: UUID?
    ) async throws {}

    private static func lookupUnavailable(
        _ session: AgentSession, _ confirmed: ConfirmedBrief, _ verb: LookupVerb
    ) async throws -> VoiceDispatchDisposition {
        struct LookupUnavailable: LocalizedError {
            var errorDescription: String? { "background tasks are not available in this configuration" }
        }
        throw LookupUnavailable()
    }

    // MARK: - Lookup returns

    /// The answer joins the live conversation's history; the island job or the decider says its line.
    func announceLookup(_ run: WorkRun, answer: LookupAnswer) async {
        // A typed-lane lookup is not spoken; its history carries the answer.
        if run.lane == .typed {
            await routeLine(TaskResultRecord(run: run, answer: answer).text, kind: .agentResult,
                            lane: .typed, scope: run.scope)
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "typed_transcript"])
            return
        }
        if keptOffLiveCall(run.scope.boardID, what: "lookup answer") {
            TurnLedger.markRun(run.id, .failed, reason: "result_dropped_kept_off_live_call")
            return
        }
        guard isConversationLive, isLive(for: run) else {
            // The board card and the person's sound told them; the next call says it (`tellUntoldResults`).
            TurnLedger.markRun(run.id, .done, fields: ["delivered": "board_card_held_for_next_call"])
            await addDoneLine(announcement: answer.spoken, fallbackTitle: run.result.name, scope: run.scope,
                              runID: run.id, taskID: nil, reason: "told_on_board_held_for_next_call")
            return
        }
        await conversationHistory?.appendAgent(TaskResultRecord(run: run, answer: answer).text)
        refreshInFlight()
        TurnLedger.markRun(run.id, .done, fields: ["delivered": "history_only"])
    }

    /// Said when the recogniser returned no words for speech it was sent.
    static let notCaughtLine = "I didn't catch that."

    /// `interrupt` cuts the reply first, as Stop does; `waitForPause` waits in `QueueSpeaker`. Never merged. A notice about another scope is not spoken into the live call. `owner` lets `SpeechQueue.cancel(owner:)` cut a consent question.
    func speakNotice(_ text: String, urgency: Urgency, lane: TurnLane = .spoken,
                     scope: ConversationScope? = nil, owner: String? = nil) async {
        guard urgency != .showOnly,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if lane == .typed {
            await routeLine(text, kind: .agentResult, lane: .typed, scope: scope)
            return
        }
        guard speaksAbout(scope?.boardID, "notice") else { return }
        guard isConversationLive else {
            await speakWithNoConversation(text, owner: owner, urgency: urgency)
            return
        }
        if let scope, scope != conversationScope {
            trace("notice about another conversation's scope — kept in Activity, not spoken")
            return
        }
        if urgency == .interrupt, let pipeline, let scope = conversationScope, canCutReply(for: scope) {
            trace("notice interrupts the reply")
            conversation.commitAssistantResponse()
            onSpeechCut?(.speechStopped)
            await speaker.interrupt()
            await pipeline.interrupt(reason: .replyCut)
        }
        speechPlayer.prepareForAnnouncements()
        let parts = SpeechChunk.withLeadingBeat([SpeechChunk(text: text, isMidSentence: false)])
        await speaker.start(Utterance(parts: parts, owner: owner), as: .announcement(urgency))
    }

    /// Never dropped for talking; held until a gap, retried once if cut. Not said if the person left `boardID` by the time it plays.
    func speakTaskResult(_ text: String, taskID: UUID, runID: UUID?, boardID: UUID? = nil,
                         scope: ConversationScope? = nil) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let ids = "task=\(BoardTaskStore.traceID(taskID)) run=\(runID.map(BoardTaskStore.traceID) ?? "none")"
        Task { @MainActor [weak self] in
            for attempt in 0..<2 {
                guard let self else { return }
                let began = Date()
                if self.isConversationLive, self.isTaskResultHeld {
                    self.trace("task result held \(ids)" + (attempt > 0 ? " again=yes" : ""))
                    let deadline = began.addingTimeInterval(Self.taskResultHoldCap)
                    while self.isConversationLive, self.isTaskResultHeld, Date() < deadline {
                        try? await Task.sleep(for: .milliseconds(250))
                    }
                }
                let held = String(format: "%.1f", Date().timeIntervalSince(began))
                guard self.speaksAbout(boardID, "task result \(ids)") else {
                    await self.addDoneLine(announcement: trimmed, fallbackTitle: nil, scope: scope, runID: runID,
                                           taskID: taskID, reason: "task_result_not_spoken_about_this_board")
                    return
                }
                self.speechPlayer.prepareForAnnouncements()
                let parts = SpeechChunk.withLeadingBeat([SpeechChunk(text: trimmed, isMidSentence: false)])
                let speaking = await self.speaker.start(Utterance(parts: parts), as: .announcement(.waitForPause))
                self.trace("task result spoken \(ids) held=\(held)" + (attempt > 0 ? " again=yes" : ""))
                let heard = await speaking.heard()
                // Only the line's own text counts: the beat before it has no words.
                let lineCut = heard.chunks.contains { $0.text.contains(where: \.isLetter) && $0.playback != .complete }
                guard lineCut else { return }
                if attempt == 0 {
                    self.trace("task result cut, offered again at the next gap \(ids)")
                } else {
                    self.trace("task result cut again, kept in Activity \(ids)")
                    // Cut or failed twice: the next resumed conversation must still see the work as finished.
                    await self.addDoneLine(announcement: trimmed, fallbackTitle: nil, scope: scope, runID: runID,
                                           taskID: taskID, reason: "task_result_cut_twice")
                }
            }
        }
    }

    // MARK: Done line

    var runPlacedIsland: ((_ taskID: UUID?, _ runID: UUID?, _ boardID: UUID?) -> Bool)?
    /// One done line per result, even when two paths drop it.
    private var doneLineKeys: Set<UUID> = []

    /// For a result that could not be spoken, so the next resumed conversation does not offer to start it again.
    func addDoneLine(announcement: String, fallbackTitle: String?, scope: ConversationScope?,
                     runID: UUID?, taskID: UUID?, reason: String) async {
        let runTag = runID.map(BoardTaskStore.traceID) ?? taskID.map(BoardTaskStore.traceID) ?? "none"
        let keys = [runID, taskID].compactMap { $0 }
        if keys.contains(where: doneLineKeys.contains) {
            trace("conversation done line skipped run=\(runTag) reason=\(reason) why=already_written")
            return
        }
        guard let scope = scope ?? conversationScope else {
            trace("conversation done line skipped run=\(runTag) reason=\(reason) why=no_scope")
            return
        }
        guard let title = Self.doneLineTitle(announcement: announcement, fallback: fallbackTitle) else {
            trace("conversation done line skipped run=\(runTag) reason=\(reason) why=no_title")
            return
        }
        doneLineKeys.formUnion(keys)
        let placed = runPlacedIsland?(taskID, runID, scope.boardID) ?? false
        let line = Self.doneLine(title: title, onBoard: placed)
        try? conversationLedger?.recordTurn(scope, speaker: .canvas, text: line)
        if isConversationLive, conversationScope == scope, let conversationHistory {
            await conversationHistory.noteCanvasLine(line)
        }
        transcriptRevision += 1
        AppModel.trace("conversation done line added run=\(runTag) reason=\(reason) "
                       + "where=\(placed ? "board" : "activity") chars=\(line.count)")
    }

    static func doneLine(title: String, onBoard: Bool) -> String {
        "Done: \(title). The result is \(onBoard ? "on the board" : "in Activity")."
    }

    static func doneLineTitle(announcement: String, fallback: String?) -> String? {
        let text = announcement.trimmingCharacters(in: .whitespacesAndNewlines)
        var title = text
        if let end = text.firstIndex(where: { ".!?\n".contains($0) }) {
            title = String(text[..<end])
        }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if title.isEmpty {
            title = (fallback ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !title.isEmpty else { return nil }
        return title.count > 120 ? String(title.prefix(120)) + "…" : title
    }

    static let taskResultHoldCap: TimeInterval = 180

    private var isTaskResultHeld: Bool {
        isTurnInProgress || speaker.isPersonSpeaking
    }

    /// Only into the conversation the notice is about.
    func noteNotice(_ line: String, scope: ConversationScope?) async {
        guard isConversationLive, scope == nil || scope == conversationScope else { return }
        await conversationHistory?.appendAgent(line)
        refreshInFlight()
    }

    /// Returns whether the voice model took it; with no live conversation, `false` and the plan's fixed line is said instead. `droppedIfHeardSince`: dropped (returning true) if the person spoke after that `hearingEpoch`.
    @discardableResult
    func respondToEvent(_ frame: EventVoiceFrame, urgency: Urgency, behindReply: Bool = false,
                        droppedIfHeardSince: Int? = nil) async -> Bool {
        guard urgency != .showOnly else { return true }
        guard isConversationLive, let pipeline else {
            trace("event voice: no live conversation; the fixed line is said instead")
            return false
        }
        if urgency == .interrupt, let scope = conversationScope, canCutReply(for: scope) {
            trace("event voice interrupts the reply")
            conversation.commitAssistantResponse()
            onSpeechCut?(.speechStopped)
            await speaker.interrupt()
            await pipeline.interrupt(reason: .replyCut)
        } else if urgency == .waitForPause, !behindReply {
            let deadline = Date().addingTimeInterval(Self.eventVoiceWaitCap)
            while isTurnInProgress, Date() < deadline {
                try? await Task.sleep(for: .milliseconds(200))
            }
            // Talk ended while it waited: the fixed line is said instead.
            guard isConversationLive, self.pipeline === pipeline else { return isConversationLive }
        }
        let history = await conversationHistory?.messagesForRequest ?? []
        if let since = droppedIfHeardSince, hearingEpoch != since {
            trace("event voice dropped reason=the person started a turn before the walk offer was said")
            return true
        }
        await pipeline.push(EventVoiceFrame(plan: frame.plan, history: history, stillCurrent: frame.stillCurrent,
                                             operationID: frame.operationID))
        return true
    }

    static let eventVoiceWaitCap: TimeInterval = 30

    /// A walk on the board in view holds announcements, as a reply does.
    var walkPlaying: (@MainActor () -> Bool)?

    /// `afterReply`: written while the reply ahead plays and queued right after it.
    @ObservationIgnored var heldMilestones: [HeldMilestone] = []

    struct MilestoneLine {
        let context: String
        let offer: Decide.Offer?
    }

    /// A loop line can go stale between writing and speaking. `now` returns the line the card's current state calls for, or nil when the person acted on the loop. Read at release and again before speaking.
    struct MilestoneCheck: Sendable {
        let planned: String
        let now: @MainActor @Sendable () -> (state: String, line: MilestoneLine?)
    }

    struct HeldMilestone {
        let boardID: UUID
        let context: String
        let walkOffer: Bool
        let afterReply: Bool
        var offer: Decide.Offer? = nil
        var check: MilestoneCheck? = nil
        /// A walk's offer is not said once the person has started a turn since.
        var heardEpoch = 0
    }

    /// A gap while a walk plays is not a gap.
    func announcementState(_ state: ConversationState) -> ConversationState {
        state == .listening && walkPlaying?() == true ? .speaking : state
    }

    var announcementState: ConversationState { announcementState(conversation.state) }

    func walkEnded() async {
        await releaseMilestones()
        let released = announcer.stateChanged(to: announcementState)
        guard !released.isEmpty else { return }
        trace("announcements released after the walk count=\(released.count)")
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    /// Held for the next gap, never over the person or a reply, and during a walk. `needsAnswers` > 0 makes it a question.
    func announceMilestone(boardID: UUID, context: String, walkOffer: Bool = false, afterReply: Bool = false,
                           offer: Decide.Offer? = nil, check: MilestoneCheck? = nil, needsAnswers: Int = 0) {
        let event: NotificationPolicy.Event = needsAnswers > 0 ? .needsYou : .progress
        let delivery = self.delivery(for: event, boardID: boardID)
        // The voice words a milestone only for the board in view; anywhere else a question is said as fixed words.
        guard delivery.speak, presence(for: boardID) == .callOnBoard else {
            // A walk offer means nothing outside its call.
            guard !walkOffer else { return }
            let board = boardName?(boardID) ?? "A board"
            let words = needsAnswers > 0
                ? SystemNotification.needsAnswers(board: board, count: needsAnswers)
                : (title: "\(board) has an update", body: "Open the board to see what changed.")
            notifyPerson?(boardID, needsAnswers > 0 ? .question : .notice, words.title, words.body)
            if delivery.speak {
                Task { await say(.init(full: words.title + ". " + words.body)) }
            }
            return
        }
        // The person started a turn before the offer was held; the turn wins.
        var turnStarted = conversation.state == .thinking
        if case .hearing = conversation.state { turnStarted = true }
        if walkOffer, turnStarted {
            trace("milestone dropped reason=the person started a turn before the walk offer was held"
                  + " board=\(boardID.uuidString.prefix(8))")
            return
        }
        heldMilestones.append(HeldMilestone(boardID: boardID, context: context, walkOffer: walkOffer,
                                            afterReply: afterReply, offer: offer, check: check,
                                            heardEpoch: hearingEpoch))
        trace("milestone held board=\(boardID.uuidString.prefix(8)) held=\(heldMilestones.count)")
        Task { await releaseMilestones() }
    }

    @discardableResult
    func dropHeldMilestones(boardID: UUID) -> Int {
        let before = heldMilestones.count
        heldMilestones.removeAll { $0.boardID == boardID }
        return before - heldMilestones.count
    }

    /// A walk's offer is stale once the person starts a turn. Deep-run milestones stay held.
    func dropHeldWalkOffers() {
        hearingEpoch &+= 1
        let before = heldMilestones.count
        heldMilestones.removeAll { $0.walkOffer }
        if heldMilestones.count < before {
            trace("milestone dropped reason=walk offer not said before the person's turn count=\(before - heldMilestones.count)")
        }
    }

    /// A walk's offer released at one count is not said once the count has moved on.
    @ObservationIgnored var hearingEpoch = 0

    /// The last line's audio tail is under a second.
    static let walkOfferGapWait: TimeInterval = 5

    /// A held milestone is otherwise said only at a state change, which may never come after a walk.
    func releaseWalkOfferAtGap() async {
        let started = Date()
        while heldMilestones.contains(where: \.walkOffer), isConversationLive,
              Date().timeIntervalSince(started) < Self.walkOfferGapWait {
            if announcementState == .listening, !isSpeaking {
                trace("walk offer released at the gap after the walk"
                      + " waited_ms=\(Int(Date().timeIntervalSince(started) * 1000))")
                await releaseMilestones()
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Milestones of a board the person left are dropped.
    func releaseMilestones() async {
        guard !heldMilestones.isEmpty else { return }
        guard isConversationLive else {
            heldMilestones = []
            return
        }
        // `afterReply` lines are written while the reply plays, then queued behind it, to avoid seconds of silence.
        let atGap = announcementState == .listening && !isSpeaking
        let behindReply = conversation.state == .speaking && walkPlaying?() != true
            && heldMilestones.allSatisfy(\.afterReply)
        guard atGap || behindReply else { return }
        let due = heldMilestones
        heldMilestones = []
        var kept = due.filter { speaksAbout($0.boardID, "milestone") }.compactMap(currentMilestone)
        guard !kept.isEmpty else { return }
        // One line at a gap: the newest milestone; the rest are on the island.
        if kept.count > 1 {
            trace("milestones collapsed count=\(kept.count) kept=1 reason=one line at a gap")
            kept = [kept[kept.count - 1]]
        }
        var plan = Decide.TurnPlan(
            intent: .answer,
            pieces: [Decide.Piece(id: "milestone", channel: Decide.StandardChannel.voice.id, content: .voice,
                                  urgency: .waitForPause)],
            placement: .none, voiceBudget: .short, grounding: .covered, source: .event, version: 1,
            actor: .localPerson)
        let last = kept[kept.count - 1]
        let length = last.walkOffer ? "Say at most two short sentences in total" : "Say one short sentence in total"
        plan.eventContext = kept.map(\.context).joined(separator: "\n\n")
            + "\n\n" + length + ", then stop. Never answer a question in this line."
        plan.offer = last.offer
        trace("milestones spoken count=\(kept.count)" + (atGap ? "" : " queued=behind reply")
              + (last.offer.map { " offer=\($0.kind.traceName)" } ?? "")
              + (last.check.map { " state=[\($0.planned)]" } ?? ""))
        let stillCurrent: (@Sendable () async -> Bool)? = last.check.map { check in
            let boardID = last.boardID
            return { [weak self] in
                await MainActor.run { self?.milestoneStillCurrent(check, boardID: boardID) ?? false }
            }
        }
        // Keeps the reply's id so a card change can stop it (`loopCardChanged`).
        let operationID = UUID()
        if let check = last.check {
            loopLineReplies.removeAll { Date().timeIntervalSince($0.at) > Self.loopLineReplyKeep }
            loopLineReplies.append(LoopLineReply(boardID: last.boardID, operationID: operationID, check: check))
        }
        await respondToEvent(EventVoiceFrame(plan: plan, stillCurrent: stillCurrent, operationID: operationID),
                             urgency: .waitForPause, behindReply: !atGap,
                             droppedIfHeardSince: last.walkOffer ? last.heardEpoch : nil)
    }

    struct LoopLineReply {
        let boardID: UUID
        let operationID: UUID
        let check: MilestoneCheck
        var at = Date()
    }

    @ObservationIgnored var loopLineReplies: [LoopLineReply] = []

    static let loopLineReplyKeep: TimeInterval = 120

    /// A card change while a loop line plays stops that line (`SpeakerSink.cutReply(ofTurn:)`). The turn reply that changed the card plays.
    func loopCardChanged(boardID: UUID, card: String) {
        guard !loopLineReplies.isEmpty else { return }
        var stale: [LoopLineReply] = []
        loopLineReplies.removeAll { line in
            guard line.boardID == boardID else { return false }
            guard line.check.now().state != line.check.planned else { return false }
            stale.append(line)
            return true
        }
        guard !stale.isEmpty, let speakerNode else { return }
        Task {
            for line in stale {
                let outcome = await speakerNode.cutReply(ofTurn: line.operationID, reason: "card changed")
                let op = String(line.operationID.uuidString.prefix(8)).lowercased()
                switch outcome {
                case let .cut(reply):
                    let now = line.check.now()
                    trace("voice reply dropped reason=card-changed reply=\(reply) card=\(card) op=\(op)"
                          + " planned=[\(line.check.planned)] now=[\(now.state)]"
                          + " outcome=\(now.line == nil ? "dropped" : "rewritten")")
                    if let next = now.line {
                        announceMilestone(boardID: boardID, context: next.context, offer: next.offer,
                                          check: MilestoneCheck(planned: now.state, now: line.check.now))
                    }
                case let .kept(reply, reason):
                    trace("voice reply not dropped reason=\(reason) reply=\(reply) card=\(card) op=\(op)")
                case .none:
                    break
                }
            }
        }
    }

    private func currentMilestone(_ held: HeldMilestone) -> HeldMilestone? {
        guard let check = held.check else { return held }
        let now = check.now()
        guard now.state != check.planned else { return held }
        trace("milestone stale board=\(held.boardID.uuidString.prefix(8)) at=release planned=[\(check.planned)]"
              + " now=[\(now.state)] outcome=\(now.line == nil ? "dropped" : "rewritten")")
        guard let line = now.line else { return nil }
        var rewritten = HeldMilestone(boardID: held.boardID, context: line.context, walkOffer: held.walkOffer,
                                      afterReply: held.afterReply)
        rewritten.offer = line.offer
        rewritten.check = MilestoneCheck(planned: now.state, now: check.now)
        rewritten.heardEpoch = held.heardEpoch
        return rewritten
    }

    /// `false` drops the line unheard; the line for the new state, if any, is held instead.
    private func milestoneStillCurrent(_ check: MilestoneCheck, boardID: UUID) -> Bool {
        let now = check.now()
        guard now.state != check.planned else { return true }
        trace("milestone stale board=\(boardID.uuidString.prefix(8)) at=reply planned=[\(check.planned)]"
              + " now=[\(now.state)] outcome=\(now.line == nil ? "dropped" : "rewritten")")
        if let line = now.line {
            announceMilestone(boardID: boardID, context: line.context, offer: line.offer,
                              check: MilestoneCheck(planned: now.state, now: check.now))
        }
        return false
    }

    var isTurnInProgress: Bool {
        switch conversation.state {
        case .hearing, .thinking, .speaking, .confirming: return true
        case .off, .listening: return isSpeaking
        }
    }

    /// Never silent. Also put in history so the model stops promising an answer.
    func announceLookupFailure(_ run: WorkRun, reason: String) async {
        let sentence = SpokenFailure.agentStopped(changed: run.measured)
        if run.lane == .typed {
            await routeLine(Self.failureEntry(for: run, reason: reason), kind: .agentResult,
                            lane: .typed, scope: run.scope)
            return
        }
        if keptOffLiveCall(run.scope.boardID, what: "lookup failure") { return }
        guard speaksAbout(run.scope.boardID, "lookup failure") else { return }
        if !isConversationLive {
            await speakNotice(sentence, urgency: .waitForPause)
            return
        }
        guard isLive(for: run) else { return }
        await conversationHistory?.appendAgent(Self.failureEntry(for: run, reason: reason))
        refreshInFlight()
        let released = announcer.submit(.init(full: sentence), state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    func announceDeepCheckFailure(_ run: WorkRun, reason: String, unchecked: [String], kept: Bool) async {
        let sentence = SpokenFailure.deepCheckStopped(unchecked: unchecked, timedOut: run.stoppedAtLimit, kept: kept)
        if run.lane == .typed {
            await routeLine("[Task failed] \(run.brief) — \(reason)", kind: .agentResult, lane: .typed, scope: run.scope)
            return
        }
        if !isConversationLive {
            await speakNotice(sentence, urgency: .waitForPause)
            return
        }
        guard isLive(for: run) else { return }
        await conversationHistory?.appendAgent("[Task failed] \(run.brief) — \(reason). " + sentence)
        refreshInFlight()
        let released = announcer.submit(.init(full: sentence), state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    func announceLookupCancelled(_ run: WorkRun, reroutedTo: String? = nil,
                                 receiptGiven: Bool = false, label: String? = nil) async {
        let line = reroutedTo.map { BackgroundTaskHistoryLine.rerouted(brief: run.brief, to: $0) }
            ?? BackgroundTaskHistoryLine.cancelled(brief: run.brief)
        if run.lane == .typed {
            await routeLine(line, kind: .agentResult, lane: .typed, scope: run.scope)
            return
        }
        if keptOffLiveCall(run.scope.boardID, what: "cancel line") { return }
        guard isLive(for: run) else { return }
        await conversationHistory?.appendAgent(reroutedTo.map {
            BackgroundTaskHistoryLine.rerouted(brief: run.brief, to: $0)
        } ?? BackgroundTaskHistoryLine.cancelled(brief: run.brief))
        refreshInFlight()
        if receiptGiven, reroutedTo == nil {
            trace("cancel announcement skipped run=\(run.id.uuidString.prefix(8)) reason=receipt-given")
            return
        }
        let released = announcer.submit(
            .init(full: "Cancelled the background task for \(label ?? Self.excerpt(run.brief))."),
            state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    // MARK: - Authored documents

    /// `line` is the model's own last line from the same stream, so no second round trip. Mirrors `announceLookup` but with no scope check: the job belongs to a board. `line` nil still releases the typed-lane entry.
    func announceAuthoring(_ job: AuthoringCoordinator.Job, line: String?) async {
        guard let landing = typedJobs.land(job.id, line: line) else { return }
        if landing.typedScope == nil, keptOffLiveCall(job.boardID, what: "island line") { return }
        if landing.typedScope == nil, !speaksAbout(job.boardID, "island landed") { return }
        await announceIslandLine(landing.line, typedScope: landing.typedScope)
    }

    /// A replay board the guide tour holds says nothing on the live call.
    private func keptOffLiveCall(_ boardID: UUID?, what: String) -> Bool {
        guard ChatReplayBoards.shared.isQuiet(boardID) else { return false }
        trace("\(what) kept off the live call: chat replay board "
              + "board=\(boardID.map { String($0.uuidString.prefix(8)) } ?? "-")")
        return true
    }

    /// Takes the same route as a landing, so a line said at a loop's speaker button is held for a gap too. `typedScope` writes it to that transcript instead.
    func announceIslandLine(_ spoken: String, typedScope: ConversationScope? = nil) async {
        let sentence = spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? AuthoringRunner.fallbackSpoken : spoken
        if let typedScope {
            await routeLine("[Canvas] " + sentence, kind: .agentResult, lane: .typed, scope: typedScope)
            return
        }
        if !isConversationLive {
            await speakWithNoConversation(sentence)
            return
        }
        // Otherwise the model re-explains what the person is looking at.
        await conversationHistory?.appendAgent("[Canvas] " + sentence)
        let released = announcer.submit(.init(full: sentence), state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    /// A walk on a board not on screen is not written to this conversation.
    func recordWalkLine(_ line: String, boardID: UUID) async {
        let board = String(boardID.uuidString.prefix(8))
        guard isConversationLive, let history = conversationHistory else {
            trace("walk line not written to chat board=\(board) reason=no live conversation")
            return
        }
        if let onScreen = activeBoardID?(), onScreen != boardID {
            trace("walk line not written to chat board=\(board) reason=board not on screen")
            return
        }
        _ = await history.appendAgent("[Canvas] " + line)
        trace("walk line chat written board=\(board) chars=\(line.count)")
    }

    /// Straight onto the queue in order, never through `CompletionAnnouncer`, which may hold or fuse lines. `onFrame` fires when caption n's first audio has played. `onFinished` fires once when the last utterance ends or is cut, even if a cancel lands during the history await.
    func announceIslandFrames(
        _ captions: [String], owner: String, onFrame: @escaping @Sendable (Int) -> Void,
        onFinished: @escaping @Sendable () -> Void = {}
    ) async {
        let plan = LoopIsland.narration(for: captions)
        guard !plan.isEmpty else {
            onFinished()
            return
        }
        // Claim the token before the await: a hold can cancel this owner meanwhile, and later enqueues then reject.
        let ownerGeneration = await speaker.beginOwnedRun(owner: owner)
        // History keeps only the captions heard, each as far as it played, as it plays. No line is matched by text.
        let history = isConversationLive ? conversationHistory : nil
        speechPlayer.prepareForAnnouncements()
        // One caption queued at a time, so a stop leaves nothing behind it and frames do not run ahead of the audio.
        let speaker = speaker
        Task {
            for line in plan {
                // `wait_ms` runs from handing the caption to the speaker to its first audio, floor wait included.
                let queuedAt = Date()
                let speaking = await speaker.start(
                    Utterance(parts: [line.chunk], owner: owner),
                    as: .announcement(.waitForPause), ownerGeneration: ownerGeneration,
                    onPartStarted: { _ in
                        guard let frame = line.frame else { return }
                        let waited = Int(Date().timeIntervalSince(queuedAt) * 1_000)
                        WalkCaptionLedger.shared.noteStarted(owner: owner, frame: frame, waitMs: waited)
                        onFrame(frame)
                    },
                    startsOnPlayedAudio: true)
                // A cut, a hold of this owner or a barge-in ends the walk.
                let heard = await speaking.heard()
                if line.frame != nil, let history {
                    let played = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !heard.wasCut {
                        _ = await history.appendAgent("[Canvas] " + line.chunk.text)
                        WalkCaptionLedger.shared.noteHeard(owner: owner, frame: line.frame ?? 0)
                        Trace.line("walk caption heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=whole")
                    } else if !played.isEmpty {
                        _ = await history.appendAgent("[Canvas] " + played + " (cut off)")
                        Trace.line("walk caption heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=cut"
                                   + " chars=\(played.count)")
                    } else {
                        Trace.line("walk caption not heard owner=\(owner) frame=\((line.frame ?? 0) + 1) history=none")
                    }
                }
                if heard.wasCut { break }
            }
            onFinished()
        }
    }

    /// Keeps `AppModel` out of the queue; relies on `SpeechQueue.cancel(owner:)`.
    func cancelAnnouncements(owner: String) async {
        await speaker.cancel(owner: owner)
    }

    func waitForSpeakerPause(owner: String) async {
        await speaker.waitForPause(owner: owner)
    }

    func waitForAnswerHeardOnSpeaker(owner: String) async -> (started: Bool, waitedMs: Int) {
        await speaker.waitForAnswerHeard(owner: owner)
    }

    /// Speaking only: `announceLookup` already put the result in history.
    func speakHeldLookupSummary(_ sentence: String, jobID: UUID? = nil, boardID: UUID? = nil) async {
        if let jobID, let scope = typedJobs.take(jobID) {
            await routeLine(sentence, kind: .canvasLine, lane: .typed, scope: scope)
            return
        }
        guard speaksAbout(boardID, "held summary") else { return }
        if !isConversationLive {
            await speakWithNoConversation(sentence)
            return
        }
        let released = announcer.submit(.init(full: sentence), state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    func announceAuthoringFailure(_ job: AuthoringCoordinator.Job, reason: String) async {
        let sentence = SpokenFailure.explanationStopped
        let detail = "[Canvas] The explanation for \(Self.excerpt(job.title)) could not be written: \(reason)."
        if let scope = typedJobs.take(job.id) {
            await routeLine(detail, kind: .agentResult, lane: .typed, scope: scope)
            return
        }
        if keptOffLiveCall(job.boardID, what: "island failure") { return }
        guard speaksAbout(job.boardID, "island failed") else { return }
        if !isConversationLive {
            await speakWithNoConversation(sentence)
            return
        }
        await conversationHistory?.appendAgent(detail)
        let released = announcer.submit(.init(full: sentence), state: announcementState)
        await speakAnnouncements(released, originals: announcer.lastReleased)
    }

    /// Only while that board is on screen. Unwired (`activeBoardID` nil) always speaks.
    private func speaksAbout(_ boardID: UUID?, _ what: String) -> Bool {
        guard let activeBoardID else { return true }
        let onScreen = activeBoardID()
        guard VoiceSessionBinding.speaksAbout(board: boardID, onScreen: onScreen) else {
            trace("\(what) for board \(boardID?.uuidString.prefix(8) ?? "-") not spoken — "
                  + "board on screen is \(onScreen?.uuidString.prefix(8) ?? "none")")
            return false
        }
        return true
    }

    private func isLive(for run: WorkRun) -> Bool {
        isConversationLive && conversationScope == run.scope
    }

    /// Includes what git shows changed, so a silent failed run is not reported as changing nothing.
    static func failureEntry(for run: WorkRun, reason: String) -> String {
        "[Task failed] \(run.brief) — \(reason)" + measuredNote(run)
    }

    /// The voice trusts git over the agent's own words.
    static func measuredNote(_ run: WorkRun) -> String {
        guard let measured = run.measured else { return "" }
        return "\n" + TaskResultRecord.measuredLabel + measured.summary
    }

    private static func excerpt(_ brief: String) -> String {
        let trimmed = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        let cut = trimmed.count > 60 ? String(trimmed.prefix(60)) + "…" : trimmed
        return "\u{201C}\(cut)\u{201D}"
    }

    /// Gated on `CANVAS_TRACE=1`. The state stream is the only sign the pipeline is alive.
    private func trace(_ message: String) {
        AppModel.trace("conversation — \(message)")
    }

    /// Ends a conversation sitting in `.listening` with nobody speaking. Not merged with VAD's `capSeconds`, which caps one turn that is too long.
    private var idleWatchdog: Task<Void, Never>?
    private var speakerPlaying = false

    /// Captions and announcements play while the pipeline stays `.listening`, so the speaker itself stops the clock.
    private func speakerPlayingChanged(_ playing: Bool) {
        speakerPlaying = playing
        guard hasConversation, case .listening = conversation.state else { return }
        trace(playing ? "no-speech clock paused: Bicycle is speaking"
                      : "no-speech clock restarted from zero: Bicycle stopped speaking")
        restartIdleWatchdog(for: conversation.state)
    }

    /// Runs only while listening and silent: `.thinking`, `.speaking` and `.confirming` may legitimately last long.
    private func restartIdleWatchdog(for state: ConversationState) {
        idleWatchdog?.cancel()
        idleWatchdog = nil
        guard case .listening = state, !speakerPlaying else { return }
        // App lines play while the conversation stays `.listening`, so any queued speech holds the clock.
        guard !isSpeaking else { return }
        let timeout = TimeInterval(voiceTuning.noSpeechTimeoutSeconds)
        idleWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, let self, self.hasConversation else { return }
            // The status poll is 100 ms; ask the queue so a line started in that gap holds the clock.
            if await self.speechQueue.isSpeaking { return }
            guard !Task.isCancelled else { return }
            if self.holdsIdleClock?() == true {
                self.restartIdleWatchdog(for: .listening)
                return
            }
            // With work pending (a run, a paused walk, a queued deep-run question) the limit is five minutes, a hard cap.
            let owedQuestion = self.conversationScope?.boardID.map {
                PresentationSkillRegistry.shared.owesDeepQuestions(board: $0)
            } ?? false
            let pendingReason = self.pendingWorkReason?()
                ?? (owedQuestion ? "a question waits on the deep run" : nil)
            if let reason = pendingReason, timeout < Self.pendingWorkIdleSeconds {
                let rest = Self.pendingWorkIdleSeconds - timeout
                self.trace("no-speech limit extended to \(Int(Self.pendingWorkIdleSeconds))s after \(Int(timeout))s"
                           + " of silence: \(reason)")
                try? await Task.sleep(nanoseconds: UInt64(rest * 1_000_000_000))
                guard !Task.isCancelled, self.hasConversation else { return }
                if await self.speechQueue.isSpeaking { return }
                guard !Task.isCancelled else { return }
                self.trace("conversation idle \(Int(Self.pendingWorkIdleSeconds))s with nobody speaking, work pending"
                           + " (\(self.pendingWorkReason?() ?? (owedQuestion ? "a question waits on the deep run" : "none now"))) — stopping at the hard cap")
                await self.stopConversation(reason: "idle_\(Int(Self.pendingWorkIdleSeconds))s_pending_work")
                return
            }
            self.trace("conversation idle \(Int(timeout))s with nobody speaking — stopping")
            await self.stopConversation(reason: "idle_\(Int(timeout))s")
        }
    }

    /// Ends rather than retargets: moving a live mic to another repository could dispatch a half-spoken brief there.
    func endConversationIfNoLongerSelected(_ selected: String?) async {
        guard VoiceSessionBinding.shouldEndConversation(
            boundTo: conversationSessionID, nowSelected: selected
        ) else { return }
        if keepsConversationOnSelection?(selected) == true {
            trace("selection moved off the conversation's session; the guide tour keeps the call")
            return
        }
        trace("selection moved off the conversation's session — stopping")
        await stopConversation(reason: "selection_moved")
    }

    /// A conversation bound elsewhere is left alone.
    func endConversation(boundTo sessionID: String) async {
        guard conversationSessionID == sessionID else { return }
        trace("the board this conversation belongs to was deleted — stopping")
        await stopConversation(reason: "board_deleted")
    }

    func stopConversation(reason: String = "user", function: String = #function, fileID: String = #fileID,
                          line: Int = #line) async {
        Trace.line("conversation stop reason=\(reason) caller=\(function)/\(fileID):\(line) "
                   + "live=\(pipeline != nil)")
        TurnLedger.hideGeneration(on: conversationScope?.boardID, reason: "conversation_stopped")
        // Cancel first: the guard below returns early without a pipeline.
        idleWatchdog?.cancel()
        idleWatchdog = nil
        // Before the guard too, so no Bicycle socket outlives the conversation.
        bicyclePlayer.endConversation()
        VoiceConnectionWarmer.shared.end()
        guard let pipeline else { return }
        GuideTourTap.post("call_stop", ["reason": .string(reason)])
        conversation.beginStopping()

        // The speech queue owns its own player; interrupt it so Stop silences pre-generated audio too.
        await speaker.interrupt()
        onSpeechCut?(.speechStopped)
        await pipeline.stop()
        // Awaited so no observer reports a state after teardown.
        await statesTask?.value
        // An unanswered heard turn is asked again next time. Read after the stop so a cut reply has committed.
        if let history = conversationHistory, let scope = conversationScope {
            await LostSpokenTurn.noteIfUnanswered(history: history, scope: scope, reason: reason)
        }

        releaseConversation(endedBy: .user)
        conversation.markIdle()
    }

    /// Shared by `stopConversation` and `conversationFailed`. Each caller shuts the pipeline down and sets status itself.
    private func releaseConversation(endedBy: JournalEvent.Speaker) {
        // A start that failed before building had no conversation to end.
        let ran = hasConversation
        if let talkRepoPath {
            self.talkRepoPath = nil
            onTalkChanged?(talkRepoPath, false)
        }
        Telemetry.shared.conversationEnded()
        releaseMicHold(reason: "conversation_ended")
        micMuteFlag.set(false)
        idleWatchdog?.cancel()
        idleWatchdog = nil
        bicyclePlayer.endConversation()
        VoiceConnectionWarmer.shared.end()
        pipeline = nil
        speakerNode = nil
        loopLineReplies = []
        if let bicycleTranscriber {
            self.bicycleTranscriber = nil
            Task { await bicycleTranscriber.close() }
        }
        conversationHistory = nil
        // Cancelled, not dropped: a failed pipeline's stream would flip a fresh start back to idle.
        statesTask?.cancel()
        statesTask = nil
        conversationGeneration &+= 1
        conversationSessionID = nil
        conversationSession = nil
        refreshInFlight()

        let scope = conversationScope
        conversationScope = nil
        if let boardID = scope?.boardID { boardRetrieval?.voiceStopped(boardID: boardID) }
        guard ran, let scope else { return }

        // A paste lives for this conversation.
        if let boardID = scope.boardID {
            canvasRegistry?.updatePastedItem(nil, for: boardID)
        }

        // Summarisation runs on the turn path (`ConversationSummaryScheduler`), not here.
        try? conversationLedger?.recordEnded(scope, by: endedBy)
    }

    /// One conversation state, from the old chain's pipeline or the shared engine's `turnState`.
    private func applyConversationState(_ state: ConversationState) {
        trace("state \(state)")
        conversation.apply(state)
        if case .speaking = state { releaseMicHold(reason: "speaking") }
        restartIdleWatchdog(for: state)
        refreshInFlight()
        // A completion that arrived mid-turn waits for the next real gap.
        let released = announcer.stateChanged(to: announcementState(state))
        if case .hearing = state { dropHeldWalkOffers() }
        if announcementState(state) == .listening || state == .speaking {
            Task { await releaseMilestones() }
        }
        if !released.isEmpty {
            // Read on the same actor tick as the release; another release could replace them before an await.
            let originals = announcer.lastReleased
            Task { await speakAnnouncements(released, originals: originals) }
        }
    }

    /// One hop per state, not per audio chunk, so the main-actor hop is off the hot path.
    private func observe(_ pipeline: Pipeline) {
        statesTask?.cancel()
        let states = pipeline.states
        let generation = conversationGeneration
        statesTask = Task { @MainActor [weak self] in
            for await state in states {
                guard let self else { return }
                guard !Task.isCancelled, self.conversationGeneration == generation else { return }
                self.applyConversationState(state)
            }
            guard let self, !Task.isCancelled, self.conversationGeneration == generation else { return }
            self.trace("states stream ended")
            // Only `Pipeline.stop()` ends the stream; `streamEnded()` tells a user stop from a fatal error.
            self.conversation.streamEnded()
        }
    }

    /// At most two seconds, so a retry finds the mic free and a hung stop cannot block Talk for good.
    private func waitForDyingPipeline() async {
        guard let stop = dyingPipelineStop else { return }
        dyingPipelineStop = nil
        // `Deadline.race`, not a task group: a group waits for all children, so the limit would not hold.
        let outcome = await Deadline.race(.seconds(2)) { await stop.value }
        let finished: Bool
        if case .value = outcome { finished = true } else { finished = false }
        if !finished { trace("the failed pipeline's stop is still running after 2 s; starting anyway") }
    }

    private func refreshInFlight() {
        guard let session = conversationSession, let summarise = inFlightSummary else {
            inFlightBox.value = nil
            recentFinishBox.value = nil
            return
        }
        inFlightBox.value = summarise(session)
        recentFinishBox.value = recentlyFinishedTask?(session) ?? nil
    }

    /// A finished or failed card, said only when `NotificationPolicy` says so, in the person's spoken style.
    func announceOutcome(_ card: OutcomeCard, boardID: UUID?) async {
        let ready = CompletionAnnouncer.text(for: card.state)
        guard delivery(for: ready == nil ? .failed : .result, boardID: boardID).speak else { return }
        let announcement = ready ?? CompletionAnnouncer.failure(of: card.sessionName)
        let away = presence(for: boardID).place == .away
        await say(AppSettings.notificationPolicy.spoken(announcement, board: away ? boardID.flatMap { boardName?($0) } : nil))
    }

    /// A result that landed while nobody listened is said once when a call starts, on its own board only.
    private func tellUntoldResults() async {
        for record in TurnRecords.untold() {
            guard let line = record.delivery?.line, !line.isEmpty,
                  speaksAbout(record.boardID, "untold result"),
                  delivery(for: .result, boardID: record.boardID).speak else { continue }
            let lead = "A task finished while you were away. "
            trace("untold result said at call start op=\(record.op.uuidString.prefix(8))")
            TurnRecords.delivered(op: record.op, how: .voice)
            let headline = CompletionAnnouncer.Announcement(full: line).headline
            await say(AppSettings.notificationPolicy.spoken(.init(full: lead + line, headline: lead + headline),
                                                            board: nil))
        }
    }

    /// Held for a gap in a call; straight out with none. Waits for the acknowledgement: PocketTTS drops input into a just-closed session.
    private func say(_ announcement: CompletionAnnouncer.Announcement) async {
        switch CompletionAnnouncer.route(state: conversation.state, live: isConversationLive) {
        case .drop:
            return
        case .speakNow where !isConversationLive:
            await speakWithNoConversation(announcement.full, owner: announcement.id)
        case .speakNow, .hold:
            let released = announcer.submit(announcement, state: announcementState)
            await speakAnnouncements(released, originals: announcer.lastReleased)
        }
    }

    // MARK: - Permission questions

    var permissions: PermissionBroker?

    /// Through `CompletionAnnouncer`, so it is not spoken over someone mid-sentence. `owner` (the request id) lets an answer from any surface cut this speech.
    func speakPermissionQuestion(_ text: String, owner: String? = nil) async {
        if let owner, let run = runForPermissionToken?(permissions?.pending.first { $0.id == owner }?.source.token ?? ""),
           run.lane == .typed {
            await routeLine(text, kind: .canvasLine, lane: .typed, scope: run.scope)
            return
        }
        let board = permissions?.pending.first { $0.id == owner }.flatMap { UUID(uuidString: $0.source.sessionID) }
        guard delivery(for: .needsYou, boardID: board).speak else { return }
        await say(.init(full: text, id: owner))
    }

    /// An answer on any surface stops the question's speech. Cuts both places it can be: the speech queue and the announcer's hold.
    func silencePermissionQuestion(_ requestID: String) {
        // Withdrawn first and synchronously: a gap opening during `cancel`'s await would release it again.
        announcer.withdraw(matching: requestID)
        Task {
            if let pipeline, isConversationLive {
                // Through the pipeline, not the queue: only `SpeakerSink` can end its reply properly; a direct cancel left `TraceProcessor.isSpeaking` stuck.
                await pipeline.push(SpeechCancelFrame(owner: requestID))
            } else {
                // No live conversation: it went straight to the queue, so cut it there.
                await speaker.cancel(owner: requestID)
            }
        }
    }

    // MARK: - Consent questions

    var consents: ConsentCoordinator?

    /// `speak` is false when the event path already said the question. A typed run's question goes to its transcript. Returns whether a gate is listening.
    @discardableResult
    func armConsentQuestion(_ consent: ConsentCoordinator.Consent, typedScope: ConversationScope?) async -> Bool {
        if let scope = typedScope {
            if isConversationLive, conversationScope == scope, let pipeline {
                await pipeline.push(ConsentQuestionFrame(question: consent.question, consentID: consent.id))
                return true
            }
            if await typedTurns.askConsent(consent.question, consentID: consent.id, scope: scope) {
                trace("consent question put to the typed lane id=\(consent.id)")
                return true
            }
            await routeLine(consent.question, kind: .canvasLine, lane: .typed, scope: scope)
            return false
        }
        guard isConversationLive, let pipeline else { return false }
        trace("consent question armed in the conversation id=\(consent.id)")
        await pipeline.push(Self.spokenConsentFrame(consent))
        return true
    }

    /// Arms a consent asked while no conversation was live, without saying it again.
    private func armOpenSpokenConsent() async {
        guard isConversationLive, let pipeline, let consent = consents?.newestOpenSpoken else { return }
        trace("consent question armed at conversation start id=\(consent.id)")
        await pipeline.push(Self.spokenConsentFrame(consent))
    }

    private nonisolated static func spokenConsentFrame(_ consent: ConsentCoordinator.Consent) -> ConsentQuestionFrame {
        ConsentQuestionFrame(question: consent.question, consentID: consent.id, speak: false,
                             expiresAt: consent.expiresAt)
    }

    private func openSpokenConsentFrame() -> ConsentQuestionFrame? {
        consents?.newestOpenSpoken.map(Self.spokenConsentFrame)
    }

    func announceAgentQuestion(_ question: AgentQuestion, boardID: UUID) {
        announceMilestone(boardID: boardID,
                          context: "The background agent working on this board asks the person: \(question.spoken)"
                              + " Put the question to them in your own words.",
                          needsAnswers: question.items.count - question.answers.count)
    }

    func withdrawConsentQuestion(_ id: String) {
        silencePermissionQuestion(id)
        Task {
            await pipeline?.push(ConsentWithdrawnFrame(consentID: id))
        }
    }

    func resolveConsent(id: String, outcome: ConsentVoiceOutcome) -> ConsentReplyAction {
        guard let consents else { return .close }
        let reply: ConsentReply
        switch outcome {
        case .answered(.allow): reply = .yes
        case .answered(.allowAll): reply = .yesToAll
        case .answered(.deny): reply = .no
        case let .conditional(words): reply = .conditional(words)
        case let .unrelated(words): reply = .unrelated(words)
        case let .unanswered(reason): reply = .unanswered(reason: reason)
        }
        return consents.reply(id, reply, via: .voice)
    }

    /// `false` means no conversation: the caller falls back. `true` means the turn was put, not answered. `originBlockID` decides where the answer lands.
    func sendUserTurn(_ text: String, context: String?, originIslandID: String? = nil,
                      originBlockID: String? = nil, source: Decide.TurnSource, pressed: AskPress? = nil) async -> Bool {
        guard isConversationLive, let pipeline else {
            // The guide tour takes clicks on its islands even with no live conversation.
            if let originIslandID, let guideIdleClick, await guideIdleClick(originIslandID, text) {
                trace("user turn taken by the guide tour while not live origin=\(originIslandID)")
                return true
            }
            // The caller then tries `sendClickAsTypedTurn` before authoring directly.
            let reason = conversation.status != .live ? "conversation_not_live" : "no_pipeline"
            trace("user turn not put reason=\(reason) conversation=\(conversation.status)"
                  + " pipeline=\(self.pipeline == nil ? "none" : "present") typed_lane=next"
                  + " origin=\(originIslandID ?? "none") block=\(originBlockID ?? "none")")
            return false
        }
        trace("user turn put to the conversation text=\(text.prefix(60)) context=\(context?.count ?? 0) chars"
              + " origin=\(originIslandID ?? "none") block=\(originBlockID ?? "none")")
        await pipeline.push(UserTurnFrame(text: text, context: context, originIslandID: originIslandID,
                                          originBlockID: originBlockID, source: source, pressed: pressed))
        return true
    }

    /// Once only: `LostSpokenTurn.take` clears the record.
    private func resendLostTurn(scope: ConversationScope) async {
        guard let lost = LostSpokenTurn.take(scope: scope) else { return }
        let operation = UUID()
        let op = operation.uuidString.prefix(8)
        let ageMs = Int(Date().timeIntervalSince(lost.at) * 1_000)
        guard isConversationLive, let pipeline else {
            Trace.line("turn resend failed after session restart op=\(op) board=\(LostSpokenTurn.boardTag(scope))"
                       + " reason=not_live age_ms=\(ageMs)")
            await speakNotice(LostSpokenTurn.missedLine, urgency: .waitForPause)
            return
        }
        Trace.line("turn resent after session restart op=\(op) board=\(LostSpokenTurn.boardTag(scope))"
                   + " chars=\(lost.text.count) age_ms=\(ageMs)")
        TurnWords.note(.carried, op: operation, words: lost.text)
        await pipeline.push(UserTurnFrame(text: lost.text, context: nil, source: .speech, operationID: operation))
    }

    /// Read on every render of the transcript field, so it uses cached tuning.
    func canTakeTypedTurn(repoPath: String) -> Bool {
        let tuning = voiceTuning
        if tuning.usesBicycleVoice { return true }
        switch tuning.modelChoice {
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            return true
        case .claudeHaiku, .gpt41MiniAPI:
            return VoiceCredential.resolve(for: tuning.modelChoice, repoPath: repoPath) != nil
        case .cursorAgent:
            return CursorRunner.defaultCandidateBinaries()
                .contains(where: { FileManager.default.isExecutableFile(atPath: $0) })
                && !tuning.voiceModelID.isEmpty
        case .customEndpoint:
            return !tuning.voiceModelID.isEmpty && !tuning.resolvedVoiceEndpointBaseURL.isEmpty
        }
    }

    private func voiceRouteSetupError(repoPath: String) -> Error {
        let tuning = voiceTuning
        switch tuning.modelChoice {
        case .cursorAgent:
            return VoiceRouteSetupError.cursorAgentMissing
        case .claudeHaiku, .gpt41MiniAPI:
            return VoicePipelineFactory.FactoryError.noCredential(repoPath: repoPath)
        case .customEndpoint:
            if tuning.voiceModelID.isEmpty {
                return VoicePipelineFactory.FactoryError.endpointIncomplete(what: "no model id")
            }
            if tuning.resolvedVoiceEndpointBaseURL.isEmpty {
                return VoicePipelineFactory.FactoryError.endpointIncomplete(what: "no base URL")
            }
            return VoicePipelineFactory.FactoryError.endpointIncomplete(
                what: "no key saved for \(tuning.resolvedVoiceEndpointBaseURL)")
        case .gpt54MiniChatGPT, .gpt56LunaChatGPT:
            return VoiceRouteSetupError.chatGPTNotConnected
        }
    }

    /// A press is a turn: the live conversation takes it, else the board's text-only lane. `false` when neither can.
    func sendClick(_ words: String, context: String? = nil, originIslandID: String?, originBlockID: String? = nil,
                   pressed: AskPress? = nil, session: AgentSession?) async -> Bool {
        if await sendUserTurn(words, context: context, originIslandID: originIslandID, originBlockID: originBlockID,
                              source: .click, pressed: pressed) { return true }
        return await sendClickAsTypedTurn(words, context: context, originIslandID: originIslandID,
                                          originBlockID: originBlockID, pressed: pressed, session: session)
    }

    /// With a live conversation on the board the turn enters it; otherwise a text-only pipeline answers with no audio. `false`, traced, when the lane cannot take it.
    func sendClickAsTypedTurn(_ text: String, context: String?, originIslandID: String?,
                              originBlockID: String?, pressed: AskPress? = nil, session: AgentSession?) async -> Bool {
        guard let session else {
            trace("click not put to the typed-turn lane reason=no_session origin=\(originIslandID ?? "none")")
            return false
        }
        guard canTakeTypedTurn(repoPath: session.cwd) else {
            trace("click not put to the typed-turn lane reason=voice_model_not_configured"
                  + " origin=\(originIslandID ?? "none")")
            return false
        }
        return await sendTypedTurn(text, session: session, repoPath: session.cwd, context: context,
                                   originIslandID: originIslandID, originBlockID: originBlockID,
                                   source: .click, pressed: pressed)
    }

    @discardableResult
    func sendTypedTurn(_ text: String, session: AgentSession, repoPath: String, context: String? = nil,
                       originIslandID: String? = nil, originBlockID: String? = nil,
                       source: Decide.TurnSource, pressed: AskPress? = nil) async -> Bool {
        let scope = resolveConversationScope?(session) ?? .session(id: session.sessionID)
        typedTurnFailure = nil
        if let boardID = scope.boardID, heldElsewhere.contains(boardID) {
            trace("typed turn refused: board held by another device")
            return false
        }
        // Two tries: a build that Talk ended midway throws `CancellationError`, and the retry goes to that conversation.
        for attempt in 1...2 {
            // Talk starting on this board counts as live.
            while conversation.status == .starting, conversationSessionID == session.id {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            var live: (scope: ConversationScope, pipeline: Pipeline)?
            if isConversationLive, let pipeline, let conversationScope { live = (conversationScope, pipeline) }
            typedInFlightBox.value = inFlightSummary?(session)
            recentFinishBox.value = recentlyFinishedTask?(session) ?? nil
            do {
                let lane = try await typedTurns.send(text, scope: scope, live: live, context: context,
                                                     originIslandID: originIslandID, originBlockID: originBlockID,
                                                     source: source, pressed: pressed,
                                                     build: textOnlyBuilder(session: session, repoPath: repoPath))
                trace("typed turn put to the \(lane == .liveConversation ? "live conversation" : "text-only pipeline")"
                      + " text=\(text.prefix(60))")
                return true
            } catch is CancellationError where attempt == 1 {
                trace("typed turn: text-only pipeline ended while building; trying again")
            } catch {
                typedTurnFailure = (scope, describe(error))
                trace("typed turn not answered: \(describe(error))")
                return false
            }
        }
        return false
    }

    func takeBackBoard(_ boardID: UUID) {
        let lane = sharedCoreLane()
        Task { await lane.send(.holdBoard(boardID: boardID, holder: nil)) }
    }

    func sharedCoreLane() -> SharedCoreTypedLane {
        if let sharedCore { return sharedCore }
        let speaker = speaker
        let boards = boardStorage
        let runs = boardRuns
        boards?.onAppended = { [weak self] scope, replied in
            self?.transcriptRevision += 1
            self?.onTurnRecorded?(scope, replied)
        }
        let lane = SharedCoreTypedLane(
            registry: { [weak self] in self?.canvasRegistry },
            speak: { text in await speaker.say(Utterance(text), as: .announcement(.waitForPause)) },
            capabilities: { SharedCoreTypedLane.macCapabilities(boards: boards, runs: runs) })
        lane.onHeldElsewhere = { [weak self] held in self?.heldElsewhere = held }
        sharedCore = lane
        return lane
    }

    func warmTypedTurns(session: AgentSession, repoPath: String) async {
        guard canTakeTypedTurn(repoPath: repoPath) else { return }
        let scope = resolveConversationScope?(session) ?? .session(id: session.sessionID)
        if let boardID = scope.boardID, heldElsewhere.contains(boardID) { return }
        if isConversationLive, conversationScope == scope { return }
        if conversation.status == .starting { return }
        typedInFlightBox.value = inFlightSummary?(session)
        await typedTurns.warm(scope: scope, build: textOnlyBuilder(session: session, repoPath: repoPath))
    }

    func typedTurnFailure(for scope: ConversationScope) -> String? {
        guard let typedTurnFailure, typedTurnFailure.scope == scope else { return nil }
        return typedTurnFailure.message
    }

    private func textOnlyBuilder(session: AgentSession, repoPath: String) -> TypedTurns.Build {
        { [weak self] scope, gate in
            guard let self else { throw CancellationError() }
            let keywords = self.resolveRecognitionKeywords?(scope) ?? AppSettings.recognitionKeywords
            self.trace("typed turn: building the text-only pipeline")
            let built = try await self.buildPipeline(session: session, repoPath: repoPath, scope: scope,
                                                     recognitionKeywords: keywords, audio: nil, ledgerGate: gate)
            return TypedTurns.TextSession(pipeline: built.pipeline, history: built.history,
                                          hasPendingQuestion: built.hasPendingQuestion)
        }
    }

    /// Synchronous, before the board's rows are purged.
    func discardTypedTurns(sessionID: String) {
        typedTurns.discard(sessionID: sessionID)
        if typedTurnFailure?.scope.sessionID == sessionID { typedTurnFailure = nil }
    }

    /// Lets lines with no run of their own (a route question, "Stopped the task") follow the turn that caused them.
    var lineLane: TurnLane?

    func withLineLane<T: Sendable>(_ lane: TurnLane, _ body: @MainActor () async throws -> T) async rethrows -> T {
        let saved = lineLane
        lineLane = lane
        defer { lineLane = saved }
        return try await body()
    }

    /// The run's lane is copied here when `FollowUpDriver` mints the job.
    private var typedJobs = TypedJobScopes()

    func noteJob(_ jobID: UUID, startedBy run: WorkRun) {
        typedJobs.note(jobID, startedBy: run)
    }

    /// Everything from the speakers shows in the Chat pane. Written to the ledger directly so it is never taken for the voice model's reply.
    func recordSpokenLine(_ heard: String, scope: ConversationScope) async {
        let text = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        try? conversationLedger?.recordTurn(scope, speaker: .canvas, text: text)
        if isConversationLive, conversationScope == scope, let conversationHistory {
            await conversationHistory.noteCanvasLine(text)
        }
        transcriptRevision += 1
    }

    var runForPermissionToken: ((String) -> WorkRun?)?

    /// The one door for Canvas's own lines. Typed-lane lines go to the transcript, never the speech queue.
    @discardableResult
    private func routeLine(_ text: String, kind: TypedTurns.LineKind, lane: TurnLane,
                           scope: ConversationScope?,
                           speak: @escaping @Sendable () async -> Void = {}) async -> Bool {
        var live: (scope: ConversationScope, history: ConversationHistoryStore)?
        if isConversationLive, let conversationScope, let conversationHistory {
            live = (conversationScope, conversationHistory)
        }
        let written = await typedTurns.route(text, kind: kind, lane: lane, scope: scope, live: live,
                                             ledger: conversationLedger, speak: speak)
        if written {
            transcriptRevision += 1
            trace("typed lane: \(kind == .canvasLine ? "line" : "result") written to the transcript, not spoken")
        }
        return written
    }

    private var isConversationLive: Bool { conversation.status == .live && pipeline != nil }
    var conversationIsLive: Bool { isConversationLive }

    /// The one reading of where the person is, for `NotificationPolicy`.
    func presence(for boardID: UUID?) -> NotificationPolicy.Presence {
        let onScreen = activeBoardID.map { VoiceSessionBinding.speaksAbout(board: boardID, onScreen: $0()) } ?? true
        // With no call, a board counts only while Bicycle is in front.
        let onBoard = onScreen && (isConversationLive || NSApplication.shared.isActive)
        return .init(onBoard ? .onBoard : .away, inCall: isConversationLive)
    }

    /// Every speak-or-banner choice asks here.
    func delivery(for event: NotificationPolicy.Event, boardID: UUID?) -> NotificationPolicy.Delivery {
        let presence = presence(for: boardID)
        let delivery = AppSettings.notificationPolicy.decide(event: event, presence: presence, board: boardID)
        trace("notification policy event=\(event.rawValue) place=\(presence.place.rawValue) call=\(presence.inCall)"
              + " board=\(boardID?.uuidString.prefix(8) ?? "-") speak=\(delivery.speak) banner=\(delivery.banner)")
        return delivery
    }

    /// Straight into `SpeechQueue`: nothing to hold for or interrupt. An unready PocketTTS falls back to the system voice rather than dropping the line.
    private func speakWithNoConversation(_ text: String, owner: String? = nil,
                                         urgency: Urgency = .waitForPause) async {
        trace("no conversation live — speaking the announcement directly")
        // Starts the model load for people who never pressed Talk; a no-op on `.system`, never blocks.
        speechPlayer.prepareForAnnouncements()
        // The beat carries the owner too, or the session's tail would block `cancel(owner:)`.
        let parts = SpeechChunk.withLeadingBeat([SpeechChunk(text: text, isMidSentence: false)])
        await speaker.start(Utterance(parts: parts, owner: owner), as: .announcement(urgency))
    }

    /// The person can start talking during `waitUntilIdle()`, so `originals` go back if the gap closes; a summary cannot be split.
    private func speakAnnouncements(
        _ announcements: [String], originals: [CompletionAnnouncer.Announcement]
    ) async {
        guard !announcements.isEmpty else { return }
        guard conversation.status == .live, pipeline != nil else {
            return
        }

        // Before the wait, so the PocketTTS load overlaps it.
        speechPlayer.prepareForAnnouncements()

        await speaker.waitUntilIdle()

        guard conversation.status == .live, pipeline != nil,
              conversation.state == .listening, announcementState == .listening
        else {
            announcer.reinstate(originals)
            return
        }

        // Only a single announcement can be owned; fused summaries rely on `CompletionAnnouncer.withdraw(matching:)`.
        let owner = originals.count == 1 ? originals[0].id : nil

        // One beat for the whole run; a pause inside a summary sounds lost.
        let chunks = SpeechChunk.withLeadingBeat(
            announcements.map { SpeechChunk(text: $0, isMidSentence: false) })
        await speaker.start(Utterance(parts: chunks, owner: owner), as: .announcement(.waitForPause))
    }

    /// The decision stays in `ConfirmationGate`; this UI sends one confirm/cancel back through its resolver.
    private func presentConfirmationWindow(
        _ prompt: ConfirmationPrompt,
        reply: @escaping @Sendable (ConfirmationDecision) async -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "Bicycle needs your confirmation"
        alert.informativeText = [
            prompt.understood.trimmingCharacters(in: .whitespacesAndNewlines),
            prompt.brief.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
        alert.addButton(withTitle: "Go Ahead")
        alert.addButton(withTitle: "Cancel")

        let answer: @Sendable (NSApplication.ModalResponse) -> Void = { response in
            Task {
                await reply(response == .alertFirstButtonReturn ? .confirm : .cancel)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: window, completionHandler: answer)
        } else {
            answer(alert.runModal())
        }
    }

    private func conversationFailed(_ message: String) {
        FileHandle.standardError.write(Data("[canvas voice] conversation failed — \(message)\n".utf8))
        Telemetry.shared.error(.other, "conversation_failed")
        GuideTourTap.post("call_stop", ["reason": .string("failed")])
        conversation.fail(message)
        // Detached: the UI must not wait on teardown to show the failure.
        let dying = pipeline
        // Kept before the release, which drops them.
        let dyingHistory = pipeline == nil ? nil : conversationHistory
        let dyingScope = conversationScope
        // Also closes a Bicycle socket a failed start opened.
        releaseConversation(endedBy: .canvas)
        let previousStop = dyingPipelineStop
        dyingPipelineStop = Task {
            await previousStop?.value
            await dying?.stop()
            // The next start waits for this task, so the note lands before it builds.
            if let dyingHistory, let dyingScope {
                await LostSpokenTurn.noteIfUnanswered(history: dyingHistory, scope: dyingScope, reason: "failed")
            }
        }
    }
}

/// `NSLock`, not an actor: read on every chunk off the main actor, written rarely.
private final class EngineChoiceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: TTSEngineChoice

    init(_ value: TTSEngineChoice) { self.value = value }

    func read() -> TTSEngineChoice {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func set(_ newValue: TTSEngineChoice) {
        lock.lock(); value = newValue; lock.unlock()
    }
}

/// The reader is a synchronous non-isolated closure and cannot await.
private final class InFlightBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: String?

    var value: String? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private final class ScopeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ConversationScope?

    var value: ConversationScope? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private final class TaskIDBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UUID?

    var value: UUID? {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

private final class FlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = false

    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }
}

/// A cancel is silent: the person hears the index's answer in the same turn.
struct SessionRecallFallback: RecallFallback {
    let session: AgentSession
    let dispatch: @MainActor @Sendable (AgentSession, String) async -> UUID?
    let cancel: @MainActor @Sendable (UUID) async -> Bool

    func dispatch(question: String) async -> (any RecallDispatch)? {
        guard let runID = await dispatch(session, question) else { return nil }
        return Sent(runID: runID, cancel: cancel)
    }

    struct Sent: RecallDispatch {
        let runID: UUID
        let cancel: @MainActor @Sendable (UUID) async -> Bool
        func cancelIfUnanswered() async -> Bool { await cancel(runID) }
    }
}

#if DEBUG
extension VoiceModel {
    func scenarioPush(_ frame: any Frame) async -> Bool {
        guard let pipeline else { return false }
        await pipeline.push(frame)
        return true
    }

    /// 0 mutes a scenario run; players keep rendering, so timing is unchanged.
    static func scenarioSetOutputVolume(_ volume: Float) {
        let mixer = audioEngine.engine.mainMixerNode
        if mixer.outputVolume != volume { mixer.outputVolume = volume }
    }

    var scenarioSpeechPlaying: Bool { speechQueue.isPlayingNow }
}
#endif

/// Hands the sample over once, whichever of done, failure or timeout comes first.
private final class VoiceSampleBox: @unchecked Sendable {
    private let need: Int
    private let level: @Sendable (Float) -> Void
    private let lock = NSLock()
    private var samples: [Float] = []
    private var result: Result<[Float], VoiceModel.VoiceSampleRecordingError>?
    private var waiter: CheckedContinuation<Result<[Float], VoiceModel.VoiceSampleRecordingError>, Never>?
    private var cleanedUp = false
    private var cleanupWaiters: [CheckedContinuation<Void, Never>] = []

    func markCleanedUp() {
        lock.lock()
        cleanedUp = true
        let waiting = cleanupWaiters
        cleanupWaiters = []
        lock.unlock()
        for waiter in waiting { waiter.resume() }
    }

    func waitCleanedUp() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if cleanedUp {
                lock.unlock()
                continuation.resume()
            } else {
                cleanupWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    init(need: Int, level: @escaping @Sendable (Float) -> Void) {
        self.need = need
        self.level = level
    }

    func append(_ chunk: [Float]) {
        var sum: Float = 0
        for s in chunk { sum += s * s }
        level(chunk.isEmpty ? 0 : (sum / Float(chunk.count)).squareRoot())
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        samples += chunk
        let full = samples.count >= need ? Array(samples.prefix(need)) : nil
        lock.unlock()
        if let full { finish(.success(full)) }
    }

    func finish(_ outcome: Result<[Float], VoiceModel.VoiceSampleRecordingError>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = outcome
        let waiting = waiter
        waiter = nil
        lock.unlock()
        waiting?.resume(returning: outcome)
    }

    func wait() async -> Result<[Float], VoiceModel.VoiceSampleRecordingError> {
        await withCheckedContinuation { continuation in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(returning: result)
            } else {
                waiter = continuation
                lock.unlock()
            }
        }
    }
}
