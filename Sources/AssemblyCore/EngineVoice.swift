import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import PerceiveCore
import Compose
import Stage

// The page owns mic, transcription and playback; the core makes every decision with the Mac's nodes. Each relayed event pushes what the Mac's VAD pushes per 256 ms chunk.

/// Deepgram's pattern: start the reply at `EagerEndOfTurn`, say it at `EndOfTurn`, drop it at `TurnResumed`.
actor SpeculativeSpeechGate: UtterancePlaying {
    let inner: any UtterancePlaying
    private var held = false
    private var closed = false
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init(inner: any UtterancePlaying) { self.inner = inner }

    var isHeld: Bool { held }

    func hold() { held = true }

    /// Held speech is dropped unsaid: it answered a turn that never ended.
    func dropHeld() {
        held = false
        closed = true
        let all = waiters
        waiters = []
        for waiter in all { waiter.resume(returning: false) }
    }

    func release() {
        held = false
        let all = waiters
        waiters = []
        for waiter in all { waiter.resume(returning: true) }
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        await play(chunk, kind: .reply, onStart: onStart)
    }

    func play(_ chunk: SpeechChunk, kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async {
        if closed { return }
        if held {
            let go = await withCheckedContinuation { waiters.append($0) }
            guard go, !closed else { return }
        }
        await inner.play(chunk, kind: kind, onStart: onStart)
    }

    func cancelCurrent() async {
        let all = waiters
        waiters = []
        for waiter in all { waiter.resume(returning: false) }
        await inner.cancelCurrent()
    }
}

@MainActor
final class EngineVoiceSession {
    let boardID: UUID
    let pipeline: Pipeline
    let transcriber: HostTranscriber
    let gate: SpeculativeSpeechGate
    let interruption: InterruptionController
    var states: Task<Void, Never>?
    var route: BicycleEngine.ChainRoute?
    /// The reply's speaker and the conversation's history, for an event's notice and voice piece.
    let speaker: QueueSpeaker
    let history: ConversationHistoryStore

    init(boardID: UUID, pipeline: Pipeline, transcriber: HostTranscriber, gate: SpeculativeSpeechGate,
         interruption: InterruptionController, speaker: QueueSpeaker, history: ConversationHistoryStore) {
        self.boardID = boardID
        self.pipeline = pipeline
        self.transcriber = transcriber
        self.gate = gate
        self.interruption = interruption
        self.speaker = speaker
        self.history = history
    }
}

@MainActor
final class EngineVoiceState {
    var session: EngineVoiceSession?
    var speaking = false
    var level: Double?
    var legacyTurn = 0
    var lastState: ConversationState?
    /// The chain is rebuilt once it is listening again.
    var routeStale = false
}

extension BicycleEngine {
    public nonisolated static let voiceOwner = "voice"

    public var isListening: Bool { voiceState.session != nil }

    /// E.g. the part a barge-in let play.
    public func voiceHeard(for id: String) async -> Heard? {
        await voicePlayer.heard(for: id)
    }

    // MARK: - Events

    func voiceToggle(on: Bool, boardID: UUID?) async {
        if !on {
            await closeVoice()
            return
        }
        let asked: UUID
        if let boardID { asked = boardID } else if let current = currentBoardID { asked = current } else {
            asked = UUID()
            Trace.line("voice: voiceToggle names no board and none was typed on; spoken turns go to a new board "
                       + asked.uuidString.prefix(8))
        }
        // A shared preview is copied when the mic opens: the voice chain is built for one board.
        guard let board = await ownedBoard(asked), mayChange(board) else {
            emitCommand(.listen(on: false, boardID: asked))
            return
        }
        if let open = voiceState.session {
            guard open.boardID != board else {
                emitCommand(.listen(on: true, boardID: board))
                return
            }
            await closeVoice(silently: true)
        }
        currentBoardID = board
        await openVoice(board: board)
        emitCommand(.listen(on: true, boardID: board))
    }

    public func stopVoice() async { await closeVoice() }

    private func openVoice(board: UUID) async {
        await ensureBoard(board)
        let session = await voiceSession(boardID: board)
        session.route = currentRoute
        voiceState.session = session
        refreshSpeechBoard()
        voiceState.routeStale = false
        voiceOn.set(true)
        voiceState.lastState = nil
        session.states = Task { [weak self] in
            for await state in session.pipeline.states {
                self?.voicePipelineState(state, of: session)
            }
        }
        await session.pipeline.start()
        Trace.line("voice: listening board=\(board.uuidString.prefix(8))")
    }

    /// The open chain keeps the route it was built with, so it is rebuilt: now when listening, else
    /// once its turn is over.
    func voiceRouteChanged() async {
        guard let session = voiceState.session, let route = session.route,
              route.credential != currentRoute.credential || route.model != currentRoute.model else {
            voiceState.routeStale = false
            return
        }
        guard voiceState.lastState == .listening || voiceState.lastState == nil else {
            voiceState.routeStale = true
            return
        }
        Trace.line("voice: settings changed (model=\(settings.model)); rebuilding the voice chain")
        let board = session.boardID
        await closeVoice(silently: true)
        await openVoice(board: board)
    }

    func voiceTranscript(partial: String?, final: String?, turnEnd: Bool, event: TranscriptEvent?,
                         turnIndex: Int?) async {
        guard let session = voiceState.session else {
            Trace.line("voice: transcript while not listening; dropped")
            return
        }
        var event = event
        if event == nil, turnEnd { event = .endOfTurn }
        // A link still being read holds the turn.
        if event == .endOfTurn, let boardID = currentBoardID { await waitForPasteReads(boardID: boardID) }
        let turn = turnIndex ?? voiceState.legacyTurn
        let words = final ?? partial ?? ""
        if event == .eagerEndOfTurn { await session.gate.hold() }
        await session.transcriber.apply(turn: turn, event: event, text: words)
        if turnIndex == nil, event == .endOfTurn { voiceState.legacyTurn += 1 }
        switch event {
        case .turnResumed:
            // The interruption stage cancels the speculative reply; the rest of the sentence joins the same message.
            await session.pipeline.push(TurnResumedFrame())
        case .endOfTurn:
            await session.gate.release()
        case .startOfTurn, .eagerEndOfTurn, nil:
            break
        }
        await chunk(session)
    }

    /// A stop never ends a turn that has words: on the web that is Flux's end of turn.
    func voiceActivity(speaking: Bool, level: Double?) async {
        let wasSpeaking = voiceState.speaking
        voiceState.speaking = speaking
        voiceState.level = level
        guard let session = voiceState.session else { return }
        if speaking, !wasSpeaking { await session.pipeline.push(UserStartedSpeakingFrame()) }
        await session.pipeline.push(activityFrame())
        if !speaking, wasSpeaking {
            let heard = await session.transcriber.current
            if heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await session.pipeline.push(UserStoppedSpeakingFrame(
                    reason: .silence, decisionReason: "the page's voice activity stopped with no words",
                    silenceSeconds: nil))
            }
        }
    }

    private func chunk(_ session: EngineVoiceSession) async {
        await session.pipeline.push(activityFrame())
        await session.pipeline.push(AudioFrame(audio: CapturedAudio(samples: [], sampleRate: 16_000)))
    }

    private func activityFrame() -> VoiceActivityFrame {
        let speaking = voiceState.speaking
        let probability = Float(voiceState.level ?? (speaking ? 1 : 0))
        return VoiceActivityFrame(probability: probability, isAboveThreshold: speaking)
    }

    private func voicePipelineState(_ state: ConversationState, of session: EngineVoiceSession) {
        guard voiceState.session === session, voiceState.lastState != state else { return }
        voiceState.lastState = state
        emitCommand(.turnState(state))
        agentRuns?.conversationChanged(state, live: true)
        if state == .listening, voiceState.routeStale {
            Task { @MainActor [weak self] in await self?.voiceRouteChanged() }
        }
    }

    func closeVoice(silently: Bool = false) async {
        guard let session = voiceState.session else {
            if !silently { emitCommand(.listen(on: false, boardID: currentBoardID)) }
            return
        }
        voiceState.session = nil
        refreshSpeechBoard()
        voiceOn.set(false)
        voiceState.speaking = false
        // A reply held on an eager end of turn is dropped, never said after `listen off`.
        await session.gate.dropHeld()
        await session.pipeline.stop()
        session.states?.cancel()
        Trace.line("voice: closed board=\(session.boardID.uuidString.prefix(8))")
        guard !silently else { return }
        emitCommand(.listen(on: false, boardID: session.boardID))
        emitCommand(.turnState(.off))
    }

    // MARK: - The chain

    /// The page sends the words as events.
    private func voiceSession(boardID: UUID) async -> EngineVoiceSession {
        let sessionID = openBoard(boardID)
        let scope = ConversationScope.board(id: boardID, sessionID: sessionID)
        let ledger = self.ledger
        let history = ConversationResume.read(ledger: ledger, scope: scope).history(ledger: ledger, scope: scope)
        let gate = SpeculativeSpeechGate(inner: voicePlayer)
        let queue = SpeechQueue(player: gate)

        let transcriber = HostTranscriber()
        var audio = TurnChainBuilder.Audio(transcriber: transcriber)
        webAudio(&audio, transcriber: transcriber, boardID: boardID)

        var speech = withCues(TurnChainBuilder.Speech(queue: queue), boardID: boardID)
        // One speaker for the reply and the event notices.
        let speaker = QueueSpeaker(queue: queue)
        speech.speaker = speaker
        var voiceTurn = voiceTurnSpec(history: history, boardID: boardID, scope: scope)
        // Jev reads the partials; with no System One route the final call is made as before.
        voiceTurn.speculativeJev = SpeculativeTurnRouter.isOn(stored: nil)
        voiceTurn.speculativeContext = voiceTurn.context
        voiceTurn.priorHistory = { await history.messagesBeforePendingTurn }
        let chain = await TurnChainBuilder.build(
            typed: false, history: history, scope: scope, ledger: ledger,
            voiceTurn: voiceTurn,
            speech: speech, audio: audio,
            confirmation: agentConfirmation(),
            // The turn-start step flushes the board's narration first, so a drawing made just
            // before speaking is in this turn's changes.
            host: TurnChainBuilder.HostStages(turnStart: turnStartStage(boardID: boardID),
                                              dispatch: agentDispatch(boardID: boardID, lane: .spoken, history: history)),
            trace: { Trace.line("voice: \($0)") })
        // A spoken chain always has its head.
        let interruption = chain.interruption!
        // The pending turn's own late words (bursty Flux relay) are not a continuation of it.
        await interruption.setPendingTranscript { history.pendingSpokenTranscriptNow }
        return EngineVoiceSession(boardID: boardID, pipeline: await Pipeline(processors: chain.processors),
                                  transcriber: transcriber, gate: gate, interruption: interruption,
                                  speaker: speaker, history: history)
    }

    /// The page's front: words and activity come as events, so a barge-in reads one more chunk for an end of turn that arrived meanwhile.
    private func webAudio(_ audio: inout TurnChainBuilder.Audio, transcriber: HostTranscriber, boardID: UUID) {
        // Off on the web: the floor claim breaks CoreVoiceParityTests under wasmtime.
        audio.claimsFloor = false
        audio.onBargeIn = { [weak self] in
            Trace.line("voice: barge-in, the reply is cut")
            Task { @MainActor [weak self] in
                guard let self, let session = self.voiceState.session, session.boardID == boardID,
                      await transcriber.providerEndedTurn() else { return }
                await self.chunk(session)
            }
        }
    }
}
