import Foundation
import Base
import RuntimeCore
import KnowledgeBase
import Decide
import Compose
import VoiceTurn

// Decide and Reply run on this node's one consumer task, so frames keep arrival order and an interruption's cancel reaches the reply's stream.
public actor VoiceTurnNode: FrameProcessor, AudioPathReader {
    /// Activity after playback is the person's; the first silence after speech is the pause.
    public nonisolated var readsVoiceActivity: Bool { true }

    public let decide: DecideProcessor
    public let reply: ReplyProcessor

    public let prefetch: BoardRetrievalPrefetch?
    public let speculativeJev: SpeculativeTurnRouter?

    /// `context` is called once per turn, not cached.
    public init(
        sender: any VoiceStreaming,
        credential: VoiceCredential,
        model: String = VoiceRequest.defaultModel,
        context: @escaping @Sendable () -> VoiceContext.Assembled,
        speculativeContext: (@Sendable () -> VoiceContext.Assembled)? = nil,
        priorHistory: (@Sendable () async -> [ConversationMessage])? = nil,
        router: (any VoiceTurnRouting)? = nil,
        retriever: (any BoardRetrieving)? = nil,
        speculativeRetrieval: Bool = false,
        speculativeJev: Bool = false,
        recallBudget: Duration = ReplyProcessor.defaultRecallBudget,
        recallLateWindow: Duration = ReplyProcessor.defaultRecallLateWindow,
        unsureBand: @escaping @Sendable () -> UnsureBandChoice = { .answer },
        browsesWebByVoice: @escaping @Sendable () -> Bool = { false },
        jevThresholds: @escaping @Sendable () -> JevThresholds = { .shipped },
        holdsUnspokenTail: Bool = true,
        speechChunker: SpokenFilterConfig.Chunker = .bicycle,
        routeQuestionHeld: @escaping @Sendable () -> Bool = { false },
        conversationScope: ConversationScope? = nil,
        dispatchSheetScope: @escaping @Sendable () -> ConversationScope? = { nil },
        recentlyFinishedTask: @escaping @Sendable () -> UUID? = { nil },
        cueTable: (@Sendable (TurnAnchor?, Bool) -> CueTable?)? = nil,
        boardState: any BoardStateProvider = EmptyBoardStateProvider(),
        staging: any PlanStaging = NoPlanStaging(),
        channels: Decide.ChannelRegistry = .shipped,
        typed: Bool = false,
        presenter: (@Sendable (PresentationRequest) async -> Void)? = nil,
        browserTabs: (any BrowserTabVoicing)? = nil,
        lateWait: Duration = ReplyProcessor.defaultLateWait,
        lateMaxAge: Duration = ReplyProcessor.defaultLateMaxAge,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        let decide = DecideProcessor(
            context: context, speculativeContext: speculativeContext, priorHistory: priorHistory,
            router: router, retriever: retriever,
            speculativeRetrieval: speculativeRetrieval, speculativeJev: speculativeJev, unsureBand: unsureBand,
            browsesWebByVoice: browsesWebByVoice, jevThresholds: jevThresholds, routeQuestionHeld: routeQuestionHeld, conversationScope: conversationScope,
            dispatchSheetScope: dispatchSheetScope, recentlyFinishedTask: recentlyFinishedTask, boardState: boardState,
            channels: channels, trace: trace)
        self.decide = decide
        self.reply = ReplyProcessor(
            sender: sender, credential: credential, model: model, context: context, router: router,
            planner: Decide.plan,
            loopListDrawing: { Decide.loopListDrawing(items: $0, plan: $1, turn: $2, board: $3, t: $4, channels: $5) },
            retriever: retriever, recallBudget: recallBudget, recallLateWindow: recallLateWindow,
            holdsUnspokenTail: holdsUnspokenTail, speechChunker: speechChunker, cueTable: cueTable, boardState: boardState, staging: staging,
            channels: channels, speaks: !typed, boardID: conversationScope?.boardID, presenter: presenter,
            browserTabs: browserTabs, lateWait: lateWait, lateMaxAge: lateMaxAge, trace: trace)
        self.prefetch = decide.prefetch
        self.speculativeJev = decide.speculativeJev
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let event as EventVoiceFrame:
            let done = await reply.respondToEvent(event, queries: queries, push: push)
            await decide.finish(done)
            return .consumed
        case let request as LLMRequestFrame:
            // Each reply names its turn, so the cue stage can tell a late act from the next turn.
            let push = push.stampingReplyStarts(turn: request.operationID, replies: reply.spokenReplies)
            // One trace line per step, so a lost turn names where it stopped.
            let op = request.operationID.uuidString.prefix(8)
            let begun = ContinuousClock.now
            Trace.line("turn start step=voice_node_received op=\(op) ms=0")
            guard let turn = await decide.decideTurn(request, push: push) else {
                _ = TurnStages.take(request.operationID)
                Trace.line("turn start step=decide_dropped op=\(op)"
                           + " ms=\(Int((ContinuousClock.now - begun) / .milliseconds(1)))")
                return .consumed
            }
            Trace.line("turn start step=decided op=\(op)"
                       + " ms=\(Int((ContinuousClock.now - begun) / .milliseconds(1)))")
            let done = await reply.run(turn, queries: queries, push: push)
            await decide.finish(done)
            watch(done.lateRevision)
            return .consumed
        default:
            return await decide.process(frame)
        }
    }

    /// The final Jev call starts on the recogniser's confirmed words, ahead of the request.
    public nonisolated func finalWordsKnown(_ words: String, operationID: UUID?) async {
        await decide.finalWordsKnown(words, operationID: operationID)
    }

    public func interrupted(push: Push) async {
        await reply.interrupted()
        await decide.interrupted()
    }

    private var queries: DecideQueries {
        let decide = self.decide
        return DecideQueries(currentTurnID: { await decide.currentTurn() },
                             recalledFiles: { await decide.recalledFiles($0) },
                             finish: { await decide.finish($0) })
    }

    /// Runs as its own revision only if its turn is still current.
    private func watch(_ wait: LateRevisionWait?) {
        guard let wait else { return }
        Task { [weak decide, weak reply] in
            let final = await wait.late.value
            guard let decide, let reply else { return }
            let activity = await decide.activity()
            let done = await reply.lateRevision(final, wait, activity: activity)
            await decide.finish(done)
        }
    }

    public var heldOfferForTests: Decide.Offer? {
        get async { await decide.heldOfferForTests }
    }

    public var heldOfferSpanForTests: OfferSpan? {
        get async { await decide.heldOfferSpanForTests }
    }

    public func fileScoringSettled() async {
        await decide.fileScoringSettled()
    }
}
