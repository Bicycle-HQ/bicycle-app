import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage

// The one turn-chain builder for the Mac and the shared engine, so a wiring change reaches both hosts.

public enum TurnChainBuilder {
    /// Every option after `presenter` is the node's own default unless the host sets it.
    public struct VoiceTurn: Sendable {
        public var sender: any VoiceStreaming
        public var credential: VoiceCredential
        public var model: String
        public var context: @Sendable () -> VoiceContext.Assembled
        public var router: (any VoiceTurnRouting)?
        public var boardState: any BoardStateProvider
        public var staging: any PlanStaging
        public var presenter: (@Sendable (PresentationRequest) async -> Void)?

        public var speculativeContext: (@Sendable () -> VoiceContext.Assembled)?
        public var priorHistory: (@Sendable () async -> [ConversationMessage])?
        public var retriever: (any BoardRetrieving)?
        public var speculativeRetrieval = false
        public var speculativeJev = false
        public var unsureBand: @Sendable () -> UnsureBandChoice = { .answer }
        public var browsesWebByVoice: @Sendable () -> Bool = { false }
        public var jevThresholds: @Sendable () -> JevThresholds = { .shipped }
        public var holdsUnspokenTail = true
        public var speechChunker: SpokenFilterConfig.Chunker = .bicycle
        public var routeQuestionHeld: @Sendable () -> Bool = { false }
        public var dispatchSheetScope: @Sendable () -> ConversationScope? = { nil }
        public var recentlyFinishedTask: @Sendable () -> UUID? = { nil }
        public var cueTable: (@Sendable (TurnAnchor?, Bool) -> CueTable?)?
        public var browserTabs: (any BrowserTabVoicing)?

        public init(sender: any VoiceStreaming, credential: VoiceCredential, model: String,
                    context: @escaping @Sendable () -> VoiceContext.Assembled,
                    router: (any VoiceTurnRouting)?,
                    boardState: any BoardStateProvider = EmptyBoardStateProvider(),
                    staging: any PlanStaging = NoPlanStaging(),
                    presenter: (@Sendable (PresentationRequest) async -> Void)?) {
            self.sender = sender
            self.credential = credential
            self.model = model
            self.context = context
            self.router = router
            self.boardState = boardState
            self.staging = staging
            self.presenter = presenter
        }
    }

    public struct Speech: Sendable {
        public var queue: SpeechQueue
        /// When `nil`, the chain makes its own.
        public var speaker: QueueSpeaker?
        /// Read by the speaker and by the spoken turn's onset.
        public var playedReplySeconds: (@Sendable () -> Double?)?
        public var fireCue: (@Sendable (Address) -> Void)?
        /// Told when a reply opens and on a barge-in.
        public var resetCues: (@Sendable (CueReset) -> Void)?
        public var cueStage = true
        /// A typed lane fires a cue as its text is shown.
        public var cueCharactersPerSecond: Double? = BicycleCloudSpeechSession.fallbackCharactersPerSecond
        public var makeChunker: (@Sendable () -> SpeechChunker)?
        /// Bicycle's expressive voice keeps its cues in the speech; they leave what is shown and saved.
        public var stripsSpeechCues = false
        public var onCommitted: (@Sendable () -> Void)?

        public init(queue: SpeechQueue, speaker: QueueSpeaker? = nil) {
            self.queue = queue
            self.speaker = speaker
        }
    }

    public struct Audio: Sendable {
        /// Empty when the host pushes their frames itself (the web's page).
        public var capture: [(String, any FrameProcessor)]
        public var transcriber: any StreamingTranscribing
        public var anchor: (any FrameProcessor)?
        public var onBargeIn: (@Sendable () -> Void)?
        /// Fires the instant a barge-in is decided.
        public var onSilence: (@Sendable () -> Void)?
        /// `nil` leaves the recogniser's own.
        public var unheardSpeech: (diagnostics: @Sendable () -> String,
                                   onUnheard: (@Sendable (UUID) async -> Void)?)?
        public var claimsFloor = true
        /// The final Jev call starts on the recogniser's final words.
        public var decidesOnFinalWords = true

        public init(capture: [(String, any FrameProcessor)] = [], transcriber: any StreamingTranscribing,
                    anchor: (any FrameProcessor)? = nil) {
            self.capture = capture
            self.transcriber = transcriber
            self.anchor = anchor
        }
    }

    /// Absent ones are left out.
    public struct HostStages: Sendable {
        public var turnStart: (any FrameProcessor)?
        public var assistantResponse: (any FrameProcessor)?
        public var dispatch: (any FrameProcessor)?
        public var spokenText: (any FrameProcessor)?

        public init(turnStart: (any FrameProcessor)? = nil, assistantResponse: (any FrameProcessor)? = nil,
                    dispatch: (any FrameProcessor)? = nil, spokenText: (any FrameProcessor)? = nil) {
            self.turnStart = turnStart
            self.assistantResponse = assistantResponse
            self.dispatch = dispatch
            self.spokenText = spokenText
        }
    }

    public struct Built: Sendable {
        public let stages: [(String, any FrameProcessor)]
        public let voiceTurn: VoiceTurnNode
        public let replies: SpokenReplyHistory
        public let speaker: SpeakerSink
        public let interruption: InterruptionController?
        public let asr: ASRProcessor?

        public var processors: [any FrameProcessor] { stages.map(\.1) }
        public var names: [String] { stages.map(\.0) }
    }

    /// `typed`: turns enter as `UserTurnFrame`s at the aggregator and `audio` is ignored. The aggregators defer to `confirmation` while it holds a question.
    public static func build(
        typed: Bool,
        history: ConversationHistoryStore,
        scope: ConversationScope?,
        ledger: (any ConversationLedger)?,
        voiceTurn: VoiceTurn,
        speech: Speech,
        audio: Audio? = nil,
        confirmation: ConfirmationGate? = nil,
        host: HostStages = HostStages(),
        onTurnTiming: (@Sendable (TurnTiming.Record, Int?) -> Void)? = nil,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) async -> Built {
        let queue = speech.queue
        let spoken = typed ? nil : audio
        let playedReplySeconds = speech.playedReplySeconds

        // The recogniser hears no turn in sound alone while Bicycle speaks.
        var interruption: InterruptionController?
        var asr: ASRProcessor?
        if let spoken {
            let controller = InterruptionController()
            await VoiceChain.wireSpeechProbes(controller, queue: queue, history: history)
            await controller.setOnDecodedSpeech { await history.confirmSpokenContinuation() }
            await controller.setOnSpeechOnset {
                let seconds = await queue.isPlaying ? playedReplySeconds?() : 0
                await history.noteSpokenContinuation(playedSeconds: seconds)
            }
            if let onBargeIn = spoken.onBargeIn { await controller.setOnBargeIn(onBargeIn) }
            if let onSilence = spoken.onSilence { await controller.setOnSilence(onSilence) }
            let recogniser = ASRProcessor(transcriber: spoken.transcriber)
            await recogniser.setSpeechPlaying { queue.isPlayingNow }
            interruption = controller
            asr = recogniser
        }

        let llm = VoiceTurnNode(
            sender: voiceTurn.sender,
            credential: voiceTurn.credential,
            model: voiceTurn.model,
            context: voiceTurn.context,
            speculativeContext: voiceTurn.speculativeContext,
            priorHistory: voiceTurn.priorHistory,
            router: voiceTurn.router,
            retriever: voiceTurn.retriever,
            speculativeRetrieval: voiceTurn.speculativeRetrieval,
            speculativeJev: voiceTurn.speculativeJev,
            unsureBand: voiceTurn.unsureBand,
            browsesWebByVoice: voiceTurn.browsesWebByVoice,
            jevThresholds: voiceTurn.jevThresholds,
            holdsUnspokenTail: voiceTurn.holdsUnspokenTail,
            speechChunker: voiceTurn.speechChunker,
            routeQuestionHeld: voiceTurn.routeQuestionHeld,
            conversationScope: scope,
            dispatchSheetScope: voiceTurn.dispatchSheetScope,
            recentlyFinishedTask: voiceTurn.recentlyFinishedTask,
            cueTable: voiceTurn.cueTable,
            boardState: voiceTurn.boardState,
            staging: voiceTurn.staging,
            typed: typed,
            presenter: voiceTurn.presenter,
            browserTabs: voiceTurn.browserTabs)
        if let asr {
            if spoken?.decidesOnFinalWords == true {
                await asr.setOnFinalWords { words, operationID in
                    await llm.finalWordsKnown(words, operationID: operationID)
                }
            }
            if let unheard = spoken?.unheardSpeech {
                await asr.setUnheardSpeech(diagnostics: unheard.diagnostics, onUnheard: unheard.onUnheard)
            }
        }

        // A sentence spoken while a question (or a stepped-past consent question) is open must not also become a fresh turn.
        var claimsNextTurn: (@Sendable () async -> Bool)?
        var holdsQuestion: (@Sendable () async -> Bool)?
        if let confirmation {
            claimsNextTurn = { [weak confirmation] in await confirmation?.claimsNextTurn() ?? false }
            holdsQuestion = { [weak confirmation] in await confirmation?.hasPendingQuestion ?? false }
        }
        var ownSpeech: (@Sendable (String, Date?) -> OwnSpeechEcho.Verdict)?
        if spoken != nil {
            ownSpeech = { queue.recentSpeech.verdict(heard: $0, startedAt: $1, source: .final) }
        }
        let userContext = UserContextAggregator(
            store: history, boardID: scope?.boardID, confirmationPending: claimsNextTurn,
            ownSpeech: ownSpeech)
        var onInterruption: (@Sendable (String) -> Void)?
        if let ledger, let scope {
            onInterruption = { [weak interruption] heard in
                Task {
                    let by = await interruption?.lastBargeInText ?? ""
                    do { try ledger.recordInterrupted(scope, heard: heard, by: by) }
                    catch { trace("interruption not recorded: \(error)") }
                }
            }
        }
        // The speaker owns the reply's history commit; a barge-in's row keeps the words that cut it.
        let replies = SpokenReplyHistory(
            store: history,
            onCommitted: speech.onCommitted,
            onInterruption: onInterruption,
            interruptedSpeech: { await queue.takeLastInterruption() },
            speechWasIdle: { await queue.takeLastInterruptFoundIdle() },
            stripsSpeechCues: speech.stripsSpeechCues)
        let assistantContext = AssistantContextAggregator(replies: replies, confirmationPending: holdsQuestion)
        let chunker = speech.makeChunker.map { SpeechChunkerProcessor(makeChunker: $0) } ?? SpeechChunkerProcessor()
        let door = speech.speaker.flatMap { $0.queue === queue ? $0 : nil } ?? QueueSpeaker(queue: queue)
        let speaker = SpeakerSink(speaker: door, playedReplySeconds: playedReplySeconds,
                                  fireCue: speech.fireCue ?? { _ in },
                                  cueCharactersPerSecond: spoken == nil ? nil : speech.cueCharactersPerSecond,
                                  history: replies)
        if let interruption { await interruption.setReplyEnded { speaker.replyEndedNow } }

        var stages: [(String, any FrameProcessor)] = []
        if let spoken, let interruption, let asr {
            stages += spoken.capture
            stages += [("interruption", interruption), ("asr", asr)]
            if let anchor = spoken.anchor { stages.append(("anchor", anchor)) }
        }
        stages.append(("userContext", userContext))
        if spoken?.claimsFloor == true { stages.append(("floorClaim", FloorClaim(speaker: door))) }
        if let turnStart = host.turnStart { stages.append(("turnStart", turnStart)) }
        stages.append(("llm", llm))
        // Cue markers leave the text here, before every node that reads it.
        if speech.cueStage {
            stages.append(("cue", CueProcessor(resetCues: speech.resetCues ?? { _ in },
                                               onIslandMention: { await history.noteIslandMention($0) })))
        }
        if let observer = host.assistantResponse { stages.append(("assistantResponse", observer)) }
        stages.append(("assistantContext", assistantContext))
        if let confirmation { stages.append(("confirmation", confirmation)) }
        if let dispatch = host.dispatch { stages.append(("dispatch", dispatch)) }
        // The typed lane writes Canvas's own lines to the transcript.
        if typed { stages.append(("transcriptLines", TranscriptLineWriter(history: history))) }
        stages.append(("chunker", chunker))
        if let observer = host.spokenText { stages.append(("spokenText", observer)) }
        stages += [
            ("speaker", speaker),
            ("trace", TraceProcessor(onTurn: onTurnTiming)),
            ("outcomeGate", OutcomeGate()),
        ]
        return Built(stages: stages, voiceTurn: llm, replies: replies, speaker: speaker,
                     interruption: interruption, asr: asr)
    }
}
