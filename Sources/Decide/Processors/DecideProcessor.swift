import Foundation
import Base
import KnowledgeBase
import VoiceTurn
import RuntimeCore

// One decider: every turn is decided by `Decide.plan`; nothing after it changes placement or dispatch, and a late final plan revises only what is not spoken.
public actor DecideProcessor {
    private let context: @Sendable () -> VoiceContext.Assembled

    /// The same assembly as `context`, without the per-turn effects the app hangs on that call.
    private let speculativeContext: @Sendable () -> VoiceContext.Assembled
    /// Read while `speculativeHistory` is empty, so the first turn after a resume sends Jev the conversation, not only the current words.
    private let priorHistory: (@Sendable () async -> [ConversationMessage])?
    private let retriever: (any BoardRetrieving)?
    /// `nil` with no retriever or with Speculative RAG off; `recall` is then the only search.
    nonisolated public let prefetch: BoardRetrievalPrefetch?
    nonisolated public let speculativeJev: SpeculativeTurnRouter?
    private var moments = SpeculativeMoments()
    /// The final Jev call starts on the recogniser's confirmed words.
    private var earlyFinal: EarlyFinal?

    struct EarlyFinal {
        let words: String
        let startedAt: ContinuousClock.Instant
        let task: Task<JevAnswers?, any Error>
    }
    private var momentOperationID: UUID?
    /// The early `needs_board_memory` answer the coverage gate reads.
    private var earlyBoardMemory: (operationID: UUID?, score: Double)?
    private var speculativeHistory: [ConversationMessage] = []
    private var speculativeTurnContext: VoiceContext.Assembled?
    /// Kept across turns; Jev's per-file answers drop them.
    private var filesInPlay = BoardFilesInPlay()
    /// Each scoring waits for the one before it, so answers apply in turn order.
    private var fileScoring: Task<Void, Never>?
    private let router: (any VoiceTurnRouting)?
    /// Read once per turn so a change in Settings applies to the next one.
    private let unsureBand: @Sendable () -> UnsureBandChoice
    /// The experimental "Browse websites by voice" setting, read per turn.
    private let browsesWebByVoice: @Sendable () -> Bool
    private let jevThresholds: @Sendable () -> JevThresholds
    private let trace: @Sendable (String) -> Void
    private let routeQuestionHeld: @Sendable () -> Bool
    /// A plain yes answers the sheet only when both are the same board.
    private let conversationScope: ConversationScope?
    private let dispatchSheetScope: @Sendable () -> ConversationScope?
    private let recentlyFinishedTask: @Sendable () -> UUID?
    private let boardStateProvider: any BoardStateProvider
    private let channels: Decide.ChannelRegistry

    private var speaking = false
    /// A late plan's age counts from here, not from the end of the reply's text.
    private var lastPlaybackEnd = Date.distantPast
    private var speakingAtTurnStart = false
    /// Words may continue a request just made for about 30 s.
    static let attachWindow: TimeInterval = 30
    /// Without Jev's answers the words are kept as context with no reply, so the voice waits rather than drop a question.
    static let drawingSpeechWaitCap: TimeInterval = 8
    /// The tour acts only on Jev's answer.
    static let guideQuestionWaitCap: TimeInterval = 1.5
    /// With no Jev plan, wait this long for Jev, then ask the person to say it again.
    static let jevFailCap: TimeInterval = 5
    private var lastActivity = Date.distantPast
    /// Invariant: Reply's barge-in count is at least this one; `VoiceTurnNode.interrupted` moves Reply's first, so it may be one ahead between hops.
    private var interruptions = 0
    private var lastVersion: (turn: UUID, version: Int)?

    /// How the newest open ask was heard. The ask itself is on its turn's record (`TurnRecords`), so it is saved.
    private var hearing: Hearing?

    private struct Hearing {
        let ask: UUID
        var playback: OfferPlayback
        var span: OfferSpan?
        var visual: PendingVisual?
        var epoch: Int
    }

    /// A view of the board's newest open ask. An ask this processor did not hold was said whole.
    private var heldOffer: HeldOffer? {
        guard let record = TurnRecords.waiting(boardID: conversationScope?.boardID),
              let held = record.waitsOn.newest else { return nil }
        guard let hearing, hearing.ask == held.ask.id else {
            return HeldOffer(offer: held.offer, turn: record.op, heldAt: held.ask.createdAt, playback: .played,
                             epoch: interruptions)
        }
        return HeldOffer(offer: held.offer, turn: record.op, heldAt: held.ask.createdAt, playback: hearing.playback,
                         span: hearing.span, visual: hearing.visual, epoch: hearing.epoch)
    }

    private var heldAskID: UUID? {
        TurnRecords.waiting(boardID: conversationScope?.boardID)?.waitsOn.newest?.ask.id
    }

    /// Holds the ask, or notes how the one already held was heard.
    private func hold(_ held: HeldOffer) {
        hearing = TurnRecords.holdOffer(held.offer, op: held.turn, boardID: conversationScope?.boardID,
                                        at: held.heldAt).map {
            Hearing(ask: $0, playback: held.playback, span: held.span, visual: held.visual, epoch: held.epoch)
        }
    }

    /// Decide clears it when the subject changes.
    private var drawDeclinedSubject: String?
    /// A held offer's heard is read from its reply's records at its span, whichever arrived first.
    private var playedRecords: [UUID: [PlayedRecord]] = [:]
    private var playedOrder: [UUID] = []
    private static let repliesKept = 8

    private var canvasRepeats: Set<String> = []

    public var heldOfferForTests: Decide.Offer? { heldOffer?.offer }
    var heldOfferPlaybackForTests: OfferPlayback? { heldOffer?.playback }
    public var heldOfferSpanForTests: OfferSpan? { heldOffer?.span }

    private var recordedPlans: (turn: UUID, versions: Set<Int>)?

    /// A late final plan applies only while its turn is still this one.
    private var currentTurnID: UUID?

    /// The sheet is not an open task, so a yes to it confirms this stand-in id.
    static let dispatchSheetTask = UUID(uuidString: "00000000-0000-0000-0000-0000000005EE")!

    /// A repeat request Canvas made does not count as a question.
    static func lastReplyAsked(_ messages: [ConversationMessage], canvasRepeats: Set<String> = []) -> Bool {
        guard let reply = messages.last(where: { $0.role == .assistant }) else { return false }
        if TurnHandoff.isRepeatRequest(reply.text, canvasRepeats: canvasRepeats) { return false }
        return reply.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("?")
    }

    /// A yes is a reply to the guess (top `turn_kind` answer_to_offer) with `accepts_pending_offer` at its cut.
    static func jevAcceptsGuess(_ answers: JevAnswers?, threshold: Double) -> Bool? {
        guard let answers else { return nil }
        return answers.turnKind?.value == .answerToOffer && (answers.acceptsPendingOffer ?? 0) >= threshold
    }

    /// A yes to a best guess, said or pressed, runs the guessed request; the stored history keeps the yes.
    private func guessedTurn(_ frame: LLMRequestFrame, utterance: String, press: AskPress?,
                             context: VoiceContext.Assembled) async -> LLMRequestFrame? {
        let askID: UUID
        let guess: String
        let source: Decide.TurnSource
        if let press {
            guard press.actionID == AskAction.yesID, let pressed = TurnRecords.ask(id: press.askID)?.held,
                  pressed.ask.isOpen, case let .meaning(_, guessed) = pressed.offer.kind, !guessed.isEmpty
            else { return nil }
            askID = press.askID
            guess = guessed
            source = .click
        } else {
            guard let held = heldOffer, case let .meaning(_, guessed) = held.offer.kind, !guessed.isEmpty,
                  heardOffer(checksPlayback: true) != nil, let id = heldAskID else { return nil }
            let t = thresholds()
            var jevSaid: Bool?
            if let router {
                let input = TurnHandoff.turnRoutingInput(utterance: utterance, messages: frame.messages,
                                                         context: context,
                                                         pendingOffer: TurnHandoff.routerOffer(held.offer),
                                                         operationID: frame.operationID)
                let outcome = await Deadline.race(.milliseconds(Int(t.finalWaitCap * 1000))) {
                    try await router.jevAnswers(.final, input)
                }
                if case let .value(answers) = outcome {
                    for line in answers?.probabilityLines("guess") ?? [] {
                        trace(line + " op=\(frame.operationID)")
                    }
                    jevSaid = Self.jevAcceptsGuess(answers, threshold: t.acceptsPendingOffer)
                }
            }
            let accepted = jevSaid ?? false
            trace("guess reply: \(accepted ? "accepts" : "does not accept") the guess"
                  + "\(jevSaid == nil ? " (no Jev answer in time)" : "") op=\(frame.operationID)")
            guard accepted else { return nil }
            askID = id
            guess = guessed
            source = frame.source
        }
        guard TurnRecords.answer(askID: askID, actionID: AskAction.yesID, source: source) else { return nil }
        trace("held offer answered: accepted op=\(frame.operationID)")
        var messages = frame.messages
        if let index = messages.lastIndex(where: { $0.role == .user }) {
            messages[index] = ConversationMessage(role: .user, text: guess)
        }
        trace("yes to the guess: the turn runs as \"\(guess.prefix(80))\" op=\(frame.operationID)")
        return LLMRequestFrame(messages: messages, userUtterance: guess, arrival: frame.arrival,
                               operationID: frame.operationID)
    }

    public static func backgroundRouteFields(in utterance: String) -> [String: String] {
        Decide.Words.backgroundRouteFields(in: utterance)
    }

    public init(
        context: @escaping @Sendable () -> VoiceContext.Assembled,
        speculativeContext: (@Sendable () -> VoiceContext.Assembled)? = nil,
        priorHistory: (@Sendable () async -> [ConversationMessage])? = nil,
        router: (any VoiceTurnRouting)? = nil,
        retriever: (any BoardRetrieving)? = nil,
        speculativeRetrieval: Bool = false,
        speculativeJev: Bool = false,
        unsureBand: @escaping @Sendable () -> UnsureBandChoice = { .answer },
        browsesWebByVoice: @escaping @Sendable () -> Bool = { false },
        jevThresholds: @escaping @Sendable () -> JevThresholds = { .shipped },
        routeQuestionHeld: @escaping @Sendable () -> Bool = { false },
        conversationScope: ConversationScope? = nil,
        dispatchSheetScope: @escaping @Sendable () -> ConversationScope? = { nil },
        recentlyFinishedTask: @escaping @Sendable () -> UUID? = { nil },
        boardState: any BoardStateProvider = EmptyBoardStateProvider(),
        channels: Decide.ChannelRegistry = .shipped,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.routeQuestionHeld = routeQuestionHeld
        self.conversationScope = conversationScope
        self.dispatchSheetScope = dispatchSheetScope
        self.recentlyFinishedTask = recentlyFinishedTask
        self.context = context
        self.speculativeContext = speculativeContext ?? context
        self.priorHistory = priorHistory
        self.router = router
        self.retriever = retriever
        self.boardStateProvider = boardState
        self.channels = channels
        // With speculative Jev on, speculative RAG waits for Jev to say the turn needs board memory.
        let gatesRetrieval = speculativeJev && router != nil
        let prefetch = speculativeRetrieval
            ? retriever.map { BoardRetrievalPrefetch(retriever: $0, gated: gatesRetrieval, trace: trace) }
            : nil
        self.prefetch = prefetch
        var opensRetrieval: (@Sendable (SpeculativeTurnRouter.Answer) async -> Void)?
        if let prefetch, gatesRetrieval {
            opensRetrieval = { answer in
                guard let score = answer.answers?.needsBoardMemory,
                      score >= jevThresholds().needsBoardMemory else { return }
                await prefetch.open(partial: answer.partial, operationID: answer.operationID,
                                    needsBoardMemory: score)
            }
        }
        let onAnswer = opensRetrieval
        self.speculativeJev = speculativeJev
            ? router.map { router in
                SpeculativeTurnRouter(ask: { try await router.jevAnswers(.pause, $0) }, trace: trace,
                                      onAnswer: onAnswer)
            }
            : nil
        self.unsureBand = unsureBand
        self.browsesWebByVoice = browsesWebByVoice
        self.jevThresholds = jevThresholds
        self.trace = trace
    }

    private func thresholds() -> Decide.Thresholds {
        var thresholds = Decide.Thresholds(jevThresholds(), unsureBand: unsureBand())
        thresholds.browsesWebByVoice = browsesWebByVoice()
        return thresholds
    }

    // MARK: - The board

    /// Heard: every chunk covering the line played, or a barge-in came after its last sentence started. An ask not
    /// heard, or whose piece never showed, stays open for its buttons but no words answer it.
    private func heardOffer(checksPlayback: Bool) -> Decide.Offer? {
        guard let held = heldOffer else { return nil }
        guard checksPlayback else { return held.offer }
        if held.playback != .played {
            let verdict = held.span.map { heard($0, cut: held.playback == .cut) }
                ?? OfferVerdict(state: held.playback == .cut ? .notHeard : .notYet, words: 0, of: 0)
            let counted = held.span == nil ? "" : " words=\(verdict.words)/\(verdict.of)"
                + " reply=\(held.span.map { String($0.reply.uuidString.prefix(8)) } ?? "-")"
            switch verdict.state {
            case .heard:
                var heard = held
                heard.playback = .played
                hold(heard)
                trace("held offer heard op=\(held.turn)\(counted)")
            case .notHeard:
                trace("held offer not heard; it stays open, not answered by words op=\(held.turn)\(counted)")
                return nil
            case .notYet:
                trace("held offer not yet heard; kept, not asked this turn op=\(held.turn)\(counted)")
                return nil
            }
        }
        // A look or deeper offer whose piece never showed was never true.
        if held.offer.isVoiceQuestion, let visual = held.visual {
            switch visual.state {
            case let .ready(address) where address.surface != "whiteboard":
                switch held.offer.kind {
                case .look: return Decide.Offer(asked: held.offer.asked, kind: .look(address))
                case .walkFlowchart: return Decide.Offer(asked: held.offer.asked, kind: .walkFlowchart(root: address))
                default: break
                }
            case .failed:
                trace("held offer's piece was not shown; it stays open, not answered by words op=\(held.turn)")
                return nil
            default:
                break
            }
        }
        return held.offer
    }

    /// The walk's spoken offer of ways deeper is held as the board's offer; it was said whole, so it counts as heard.
    private func adoptSpokenWalkOffer(_ board: Decide.BoardState) {
        guard let island = board.skillIsland?.surface,
              let spoken = PresentationSkillRegistry.shared.takeSpokenWalkOffer(island: island) else { return }
        // Jev's `offer_choice` picks one; no words are read.
        let options = Self.waysDeeperOptions(board)
        guard !options.isEmpty else { return }
        let kind: Decide.OfferKind = .waysDeeper(island: island, options: options, pr: board.pullRequest?.ref)
        hold(HeldOffer(offer: Decide.Offer(asked: spoken.line, kind: kind), turn: heldOffer?.turn ?? UUID(),
                       heldAt: spoken.at, playback: .played, epoch: interruptions))
        trace("walk offer held kind=\(kind.traceName) island=\(island) chars=\(spoken.line.count)")
    }

    /// A yes to the deep-dive offer walks the deep-dive island.
    private func adoptDeepDiveOffer(_ board: Decide.BoardState) {
        let islands = Set(board.places.filter { $0.kind == .island }.map(\.address.surface))
        guard let offer = PresentationSkillRegistry.shared.takeDeepDiveOffer(among: islands) else { return }
        hold(HeldOffer(offer: Decide.Offer(asked: offer.line, kind: .walkFlowchart(root: Address(surface: offer.island))),
                       turn: heldOffer?.turn ?? UUID(), heldAt: offer.at, playback: .played, epoch: interruptions))
        trace("deep dive offer held island=\(offer.island) chars=\(offer.line.count)")
    }

    static func waysDeeperOptions(_ board: Decide.BoardState) -> [JevAnswers.Option] {
        guard let held = board.skillIsland,
              let skill = PresentationSkillRegistry.shared.skill(held.skill) else { return [] }
        // Every option stays, so Jev can still match a reply to any of them. Layers not drawn yet come first,
        // in contract order, because the buttons show only the first few.
        let offers = skill.presentation.offers.filter { $0.action != "steps" || !held.changeSteps.isEmpty }
        let drawn = { (offer: PresentationSkill.Presentation.Offer) in offer.section.map(held.drawn.contains) ?? false }
        return (offers.filter { !drawn($0) } + offers.filter(drawn))
            .map { JevAnswers.Option(key: $0.id, label: $0.says) }
    }

    struct PlayedRecord: Sendable {
        let start: Int
        let end: Int
        let complete: Bool
        /// A cut chunk whose first sample played reaches at least one unit past its start, even when its player counts no frames (system voice).
        let reach: Int

        init(_ position: SpokenPosition, _ playback: UtterancePlayback, started: Bool = false) {
            start = position.start
            end = position.end
            complete = playback.isComplete
            if playback.isComplete {
                reach = position.end
                return
            }
            var reached = position.start
            if playback.framesGenerated > 0 {
                let share = min(1, Double(playback.framesPlayed) / Double(playback.framesGenerated))
                reached += Int((Double(position.length) * share).rounded(.down))
            }
            if started || playback.framesPlayed > 0, position.length > 0 {
                reached = max(reached, position.start + 1)
            }
            reach = reached
        }
    }

    struct OfferVerdict: Equatable {
        enum State { case heard, notHeard, notYet }
        let state: State
        let words: Int
        let of: Int
    }

    private func notePlayed(_ frame: UtterancePlayedFrame) {
        guard let position = frame.position else { return }
        if playedRecords[position.reply] == nil {
            playedOrder.append(position.reply)
            while playedOrder.count > Self.repliesKept { playedRecords[playedOrder.removeFirst()] = nil }
        }
        playedRecords[position.reply, default: []].append(PlayedRecord(position, frame.playback,
                                                                       started: frame.started))
    }

    func heard(_ span: OfferSpan, cut: Bool) -> OfferVerdict {
        Self.verdict(span, records: playedRecords[span.reply] ?? [], cut: cut)
    }

    static func verdict(_ span: OfferSpan, records: [PlayedRecord], cut: Bool) -> OfferVerdict {
        let words = span.wordStarts.filter { word in records.contains { $0.start <= word && word < $0.reach } }.count
        let total = span.wordStarts.count
        var covered = span.start
        for record in records.filter(\.complete).sorted(by: { $0.start < $1.start }) where record.start <= covered {
            covered = max(covered, record.end)
        }
        if covered >= span.end { return OfferVerdict(state: .heard, words: words, of: total) }
        guard cut else { return OfferVerdict(state: .notYet, words: words, of: total) }
        let lastStarted = records.contains { $0.reach > $0.start && $0.reach > span.lastStart && $0.start < span.end }
        return OfferVerdict(state: lastStarted ? .heard : .notHeard, words: words, of: total)
    }

    private func noteActivity(startsTurn: Bool = false) {
        lastActivity = Date()
        if startsTurn, speaking { speakingAtTurnStart = true }
    }

    /// An offer held after this barge-in is not touched; whether a cut offer was heard is read later from its records.
    public func interrupted() {
        earlyFinal?.task.cancel()
        earlyFinal = nil
        interruptions += 1
        lastActivity = Date()
        speaking = false
        lastPlaybackEnd = Date()
        guard let held = heldOffer, held.epoch < interruptions else { return }
        cut(held)
    }

    private func cut(_ held: HeldOffer) {
        guard held.playback == .pending else { return }
        var cut = held
        cut.playback = .cut
        hold(cut)
    }

    /// Its open tasks are the board's real tasks only, so a turn is never sent to a task Jev did not name.
    private func currentBoard(lastReplyAsked: Bool, messages: [ConversationMessage]?,
                              turn: UUID?) async -> Decide.BoardState {
        await boardWithHeldOffer(lastReplyAsked: lastReplyAsked, messages: messages, turn: turn).board
    }

    /// `turn` is the turn being planned; the words it may add to come from the board's earlier turn records.
    /// `heldAsk` is the ask whose offer the board holds, when one does.
    private func boardWithHeldOffer(lastReplyAsked: Bool, messages: [ConversationMessage]?, turn: UUID?,
                                    press: AskPress? = nil) async -> (board: Decide.BoardState, heldAsk: UUID?) {
        var board = await boardStateProvider.boardState()
        var heard: (offer: Decide.Offer, ask: UUID)?
        adoptSpokenWalkOffer(board)
        adoptDeepDiveOffer(board)
        if let offer = heardOffer(checksPlayback: messages != nil), let ask = heldAskID {
            board.pendingOffer = offer
            heard = (offer, ask)
            board.pendingOfferHeldAt = heldOffer?.heldAt
        }
        // The open question is read fresh each turn: one answered on the island must not be answered again.
        if case .agentQuestion? = board.pendingOffer?.kind { board.pendingOffer = nil }
        if board.pendingOffer == nil, let offer = await boardStateProvider.agentQuestion() {
            board.pendingOffer = offer
        }
        board.speaking = speaking || speakingAtTurnStart
        board.drawDeclinedSubject = drawDeclinedSubject
        if board.pendingOffer == nil, let sheet = dispatchSheetScope(), sheet == conversationScope,
           !lastReplyAsked {
            // A plain yes presses Send on this board's sheet unless the voice's last reply asked
            // something.
            board.pendingOffer = Decide.Offer(asked: "", kind: .consent(task: Self.dispatchSheetTask))
        }
        if board.pendingOffer == nil, routeQuestionHeld() {
            board.pendingOffer = Decide.Offer(asked: "", kind: .route(ambiguity: "", brief: ""))
        }
        if let finished = recentlyFinishedTask() {
            board.recentlyFinishedTask = true
            board.recentlyFinishedTaskID = finished
        }
        let boardID = conversationScope?.boardID
        board.earlierRequest = TurnRecords.unsentRequest(boardID: boardID, before: turn)
        // While the guide tour runs, nothing is dispatched (`Decide.plan`).
        board.guideTour = await boardStateProvider.guideTourActive()
        if board.guideTour { board.guideHoldsSideEffects = await boardStateProvider.guideTourHoldsSideEffects() }
        if let question = await boardStateProvider.guideQuestion() {
            board.pendingOffer = Decide.Offer(asked: question.asked, kind: .guide(question))
        }
        board.justMadeRequest = TurnRecords.justOpenedTask(boardID: boardID, within: Self.attachWindow)
        // A press answers the ask it was pressed on, whatever else waits; one already answered holds nothing.
        if let press {
            let pressed = TurnRecords.ask(id: press.askID)?.held
            let open = pressed?.ask.isOpen == true ? pressed : nil
            board.pendingOffer = open?.offer
            board.pendingOfferHeldAt = open?.ask.createdAt
            return (board, open?.ask.id)
        }
        return (board, heard.flatMap { board.pendingOffer == $0.offer ? $0.ask : nil })
    }

    static let pullRequestSizeWait: Duration = .milliseconds(600)

    static func pasteWaitMilliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds) * 1000 + Int(duration.components.attoseconds / 1_000_000_000_000_000)
    }

    static func recentTexts(_ messages: [ConversationMessage]) -> [String] {
        messages.suffix(20).map(\.text)
    }

    // MARK: - Speculative calls

    /// The pause call reads the held offer whenever it is within its lifetime; the final call only once heard.
    private func speculativeInput(_ partial: String, operationID: UUID?, asksBoardMemory: Bool,
                                  readsOfferAsFinal: Bool = false) async -> VoiceTurnRoutingInput {
        await seedSpeculativeHistory()
        let base: VoiceContext.Assembled
        if let cached = speculativeTurnContext {
            base = cached
        } else {
            base = speculativeContext()
            speculativeTurnContext = base
        }
        var files = filesInPlay
        if let ready = await prefetch?.readyFiles(), !ready.isEmpty { files.admit(ready) }
        var board = await currentBoard(lastReplyAsked: Self.lastReplyAsked(speculativeHistory,
                                                                           canvasRepeats: canvasRepeats),
                                       messages: readsOfferAsFinal ? speculativeHistory : nil,
                                       turn: operationID)
        // Never waits here; the size fetch started now is found by the final call.
        board.pullRequest = await boardStateProvider.pullRequest(
            words: partial, history: Self.recentTexts(speculativeHistory), waitingAtMost: .zero)
        var input = TurnHandoff.turnRoutingInput(
            utterance: partial,
            messages: speculativeHistory + [ConversationMessage(role: .user, text: partial)],
            context: base.addingBoardFiles(files.files),
            pendingOffer: TurnHandoff.routerOffer(board.pendingOffer),
            operationID: operationID)
        input.asksBoardMemory = asksBoardMemory
        input.board = board
        input.browsesWeb = browsesWebByVoice()
        return input
    }

    private func ask(_ call: SpeculativeMoments.Call) async {
        guard case let .early(text) = call else { return }
        await seedSpeculativeHistory()
        startEarlyCall(text)
    }

    /// The check after the read keeps a copy a turn set while this one waited.
    private func seedSpeculativeHistory() async {
        guard speculativeHistory.isEmpty, let priorHistory else { return }
        let prior = await priorHistory()
        guard speculativeHistory.isEmpty else { return }
        speculativeHistory = prior
    }

    private func startEarlyCall(_ partial: String) {
        guard let router else { return }
        // Every call in a turn gets the same context and the whole conversation.
        let base: VoiceContext.Assembled
        if let cached = speculativeTurnContext {
            base = cached
        } else {
            base = speculativeContext()
            speculativeTurnContext = base
        }
        let input = TurnHandoff.turnRoutingInput(
            utterance: partial, messages: speculativeHistory + [ConversationMessage(role: .user, text: partial)],
            context: base.addingBoardFiles(filesInPlay.files), pendingOffer: nil, operationID: momentOperationID)
        let prefetch = self.prefetch
        let thresholds = self.jevThresholds
        let trace = self.trace
        Task {
            let answered = try? await router.jevAnswers(.early, input)
            guard let score = answered?.needsBoardMemory else { return }
            self.earlyBoardMemory = (input.operationID, score)
            let operation = input.operationID.map { " op=\($0)" } ?? ""
            trace("early jev\(operation) partial=\(SpeculativeTurnRouter.quote(partial)) needs_board_memory="
                  + String(format: "%.2f", score))
            guard let prefetch, score >= thresholds().needsBoardMemory else { return }
            await prefetch.open(partial: partial, operationID: input.operationID, needsBoardMemory: score)
        }
    }

    // MARK: - The final call, started on the final words

    /// The final Jev call starts once the recogniser confirms the words; none starts for a held
    /// best guess.
    public func finalWordsKnown(_ words: String, operationID: UUID?) {
        guard let router else { return }
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if let held = heldOffer, case .meaning = held.offer.kind { return }
        earlyFinal?.task.cancel()
        let trace = self.trace
        let task = Task<JevAnswers?, any Error> { [weak self] in
            guard let input = await self?.earlyFinalInput(text, operationID: operationID) else { return nil }
            trace("jev final call started on the final words, ahead of the request"
                  + (operationID.map { " op=\($0)" } ?? ""))
            return try await router.jevFinalEarly(input)
        }
        earlyFinal = EarlyFinal(words: text, startedAt: .now, task: task)
    }

    private func earlyFinalInput(_ words: String, operationID: UUID?) async -> VoiceTurnRoutingInput {
        await speculativeInput(words, operationID: operationID, asksBoardMemory: false, readsOfferAsFinal: true)
    }

    private func takeEarlyFinal(for utterance: String) -> EarlyFinal? {
        defer { earlyFinal = nil }
        guard let early = earlyFinal else { return nil }
        guard Decide.normalised(early.words) == Decide.normalised(utterance) else {
            early.task.cancel()
            trace("jev final call on the final words not used: the request's words differ")
            return nil
        }
        return early
    }

    public func fileScoringSettled() async {
        await fileScoring?.value
    }

    /// Per-file keep/drop is its own call after the reply; nothing waits for it, and a missing
    /// answer keeps the file.
    private func startFileScoring(router: any VoiceTurnRouting, input: VoiceTurnRoutingInput) {
        let previous = fileScoring
        let trace = self.trace
        fileScoring = Task { [weak self] in
            await previous?.value
            let probabilities: [String: Double]
            do {
                probabilities = try await router.routeFiles(input)
            } catch {
                trace("file scoring failed; files in play kept — \(error.localizedDescription)")
                return
            }
            await self?.applyFileScores(probabilities)
        }
    }

    private func applyFileScores(_ probabilities: [String: Double]) {
        guard !probabilities.isEmpty else { return }
        let before = Set(filesInPlay.files.map(\.sourceID))
        filesInPlay.apply(probabilities: probabilities, thresholds: jevThresholds())
        let dropped = before.subtracting(filesInPlay.files.map(\.sourceID))
        if !dropped.isEmpty { trace("board files dropped by Jev: \(dropped.sorted().joined(separator: ", "))") }
    }

    public func process(_ frame: any Frame) async -> FrameDisposition {
        switch frame {
        case is TTSStartedFrame:
            speaking = true
            return .pass
        case is TTSStoppedFrame:
            speaking = false
            lastPlaybackEnd = Date()
            return .pass
        case let played as UtterancePlayedFrame:
            notePlayed(played)
            return .pass
        case is UserStartedSpeakingFrame:
            noteActivity(startsTurn: true)
            return .pass
        case let partial as InterimTranscriptionFrame:
            if !partial.text.trimmingCharacters(in: .whitespaces).isEmpty {
                noteActivity()
                // The first partial of another operation ends the turn whose late plan may still land.
                if let operation = partial.operationID, operation != currentTurnID { currentTurnID = nil }
            }
            // With speculative Jev on, retrieval waits until Jev says the turn needs board memory.
            await prefetch?.offer(partial.text)
            if let speculativeJev {
                if let operationID = partial.operationID { momentOperationID = operationID }
                for call in moments.partial(partial.text) { await ask(call) }
                if await speculativeJev.wants(partial.text) {
                    await speculativeJev.send(await speculativeInput(partial.text, operationID: momentOperationID,
                                                                     asksBoardMemory: !moments.askedEarly))
                }
            }
            return .pass
        case let activity as VoiceActivityFrame:
            // Voice activity while Canvas speaks may be its own echo; only
            // activity after playback is the person's.
            if activity.isAboveThreshold, !speaking { noteActivity() }
            return .pass
        case let turn as UserTurnFrame:
            noteActivity(startsTurn: turn.source != .speech)
            return .pass
        case is TranscriptionFrame:
            // The final transcript arrives after its request was answered, or with none; either way the turn and its prefetch are over.
            await prefetch?.endTurn()
            await speculativeJev?.endTurn()
            moments.endTurn()
            speculativeTurnContext = nil
            earlyBoardMemory = nil
            return .pass
        default:
            return .pass
        }
    }


    public func decideTurn(_ requestFrame: LLMRequestFrame, push: Push) async -> DecidedTurn? {
        let stagesOp = requestFrame.operationID
        TurnStages.stamp("turn_start→decide", stagesOp)
        let finalWordsAt = ContinuousClock.now
        lastActivity = Date()
        // An empty `messages` would only produce a provider 400 later.
        guard !requestFrame.messages.isEmpty else {
            await push(LLMResponseEndFrame(stopReason: "error"))
            await push(OutcomeFrame(outcome: .failed("The request carried no conversation to send.")))
            return nil
        }

        // A link pasted just before the question may still be read; wait at most `pullRequestSizeWait`.
        let pasteWait = await PastedContentStore.shared.waitForRecentReads(atMost: Self.pullRequestSizeWait)
        if pasteWait.waited > .milliseconds(50) || pasteWait.pending > 0 {
            trace("paste content wait op=\(requestFrame.operationID) "
                  + "waited_ms=\(Self.pasteWaitMilliseconds(pasteWait.waited)) still_reading=\(pasteWait.pending)")
        }
        TurnStages.stamp("paste_content", stagesOp)
        let baseContext = context()
        TurnStages.stamp("context", stagesOp)
        let spoken = requestFrame.userUtterance
            ?? requestFrame.messages.last(where: { $0.role == .user })?.text
            ?? ""
        let pressed = requestFrame.arrival?.pressed
        let guessed = await guessedTurn(requestFrame, utterance: spoken, press: pressed, context: baseContext)
        // A press the guess took is spent; the turn runs as the guess.
        let press = guessed == nil ? pressed : nil
        TurnStages.stamp("guess", stagesOp)
        let requestFrame = guessed ?? requestFrame
        let utterance = guessed?.userUtterance ?? spoken
        trace("voice turn op=\(requestFrame.operationID) final=\(utterance)")
        TurnEndClock.mark()
        currentTurnID = requestFrame.operationID
        // Word-rule cues read the new words, so the earlier half of a joined request does not hide a cue.
        let segment = requestFrame.newWords ?? utterance
        let speculativeOn = speculativeJev != nil
        let early = takeEarlyFinal(for: utterance)
        let pauseAnswer = await speculativeJev?.endTurn(final: utterance)
        TurnStages.stamp("jev_pause_grace", stagesOp)
        // Not an early answer left from an earlier turn.
        let earlyMemory = pauseAnswer?.answers?.needsBoardMemory ?? earlyBoardMemory.flatMap { early in
            early.operationID == momentOperationID || early.operationID == requestFrame.operationID
                ? early.score : nil
        }
        earlyBoardMemory = nil
        moments.endTurn()
        speculativeTurnContext = nil
        let arrival = requestFrame.arrival
        let anchor = arrival.flatMap { arrived in
            arrived.originIslandID.flatMap { island in
                arrived.originBlockID.map { TurnAnchor(islandID: island, blockID: $0) }
            }
        }
        // Spoken words about a selection are anchored but have no origin island.
        let origin = requestFrame.source == .speech ? nil : arrival?.originIslandID
        if let anchor {
            trace("turn anchored op=\(requestFrame.operationID) island=\(anchor.islandID) block=\(anchor.blockID)")
        }
        guard !Task.isCancelled else {
            early?.task.cancel()
            return nil
        }

        // Retrieval never blocks the turn; files in play are re-read so a changed one goes at its
        // new version.
        let taken = await prefetch?.takeFilesAndPassages(for: utterance)
        TurnStages.stamp("prefetch_take", stagesOp)
        let found = taken?.files ?? []
        if let retriever, !filesInPlay.entries.isEmpty {
            filesInPlay.refresh(await retriever.reload(filesInPlay.files))
        }
        TurnStages.stamp("files_reload", stagesOp)
        filesInPlay.admit(found)
        let assembledContext = baseContext.addingBoardFiles(filesInPlay.files)
        if !filesInPlay.entries.isEmpty {
            trace("board files in play: " + filesInPlay.files.map { "\($0.path) (\($0.tokens) tokens)" }
                .joined(separator: ", ") + "; \(filesInPlay.totalTokens) tokens, \(found.count) found this turn")
        }
        let messages = requestFrame.messages
        let lastAsked = Self.lastReplyAsked(messages, canvasRepeats: canvasRepeats)
        speculativeHistory = messages
        let fileRefs = filesInPlay.files.map { VoiceTurnRoutingInput.FileInPlay(id: $0.sourceID, path: $0.path,
                                                                                title: $0.title) }

        let boardAndHeld = await boardWithHeldOffer(lastReplyAsked: lastAsked, messages: messages,
                                                    turn: requestFrame.operationID, press: press)
        var current = boardAndHeld.board
        let heldAsk = boardAndHeld.heldAsk
        TurnStages.stamp("current_board", stagesOp)
        // Only a PR first named in the final words waits, at most `pullRequestSizeWait`; sizes are cached per PR.
        current.pullRequest = await boardStateProvider.pullRequest(
            words: segment, history: Self.recentTexts(messages), waitingAtMost: Self.pullRequestSizeWait)
        TurnStages.stamp("pull_request", stagesOp)
        if Decide.CodeLook.asksToLookAtCode(segment) {
            current.codeLook = await boardStateProvider.codeLook(for: segment)
            if current.codeLook == nil, !Decide.CodeLook.asksForChanges(segment) {
                let retrieved = found.filter { $0.kind == .code || $0.kind == .doc }.map(\.path)
                current.subjectCode = await boardStateProvider.subjectCode(previewFolders: current.previewProjects,
                                                                           retrieved: retrieved)
            }
        }
        TurnStages.stamp("code_look", stagesOp)
        if let earlier = requestFrame.earlierWords {
            current.mergedRequest = earlier
            trace("turn merged onto an unfinished request op=\(requestFrame.operationID) "
                  + "earlier=\(earlier.prefix(80)) new=\(segment.prefix(80))")
        }
        current.guideLine = await boardStateProvider.guideLine(for: segment, source: requestFrame.source)
        if let line = current.guideLine {
            trace(line.isEmpty ? "guide tour kept the turn quiet op=\(requestFrame.operationID)"
                  : "guide tour took the turn op=\(requestFrame.operationID) line=\(line.prefix(60))")
        }
        let board = current
        speakingAtTurnStart = false
        let turn = Decide.Turn(id: requestFrame.operationID, text: segment, by: .localPerson,
                               source: requestFrame.source, anchors: anchor.map { [$0.address] } ?? [], at: Date(),
                               origin: origin, pressed: press)
        let t = thresholds()
        var input = TurnHandoff.turnRoutingInput(utterance: utterance, messages: messages,
                                          context: assembledContext,
                                          pendingOffer: TurnHandoff.routerOffer(board.pendingOffer),
                                          operationID: requestFrame.operationID)
        input.board = board
        input.browsesWeb = browsesWebByVoice()
        // `drawing_speech` is asked of spoken turns only; a typed turn or click is always answered.
        let drawingSpeechTurn = board.drawingPeriod && turn.source == .speech
        input.board?.drawingPeriod = drawingSpeechTurn

        // Only the final transcript may make Canvas ask again (`request_intelligible`) or wait (`request_finished`).
        var pausePlan: Decide.TurnPlan?
        if let pauseAnswer, var answers = pauseAnswer.answers,
           Decide.acceptsPausePlan(partial: pauseAnswer.partial, final: utterance) {
            answers.requestIntelligible = nil
            answers.requestFinished = nil
            if answers.needsBoardMemory == nil { answers.needsBoardMemory = earlyMemory }
            pausePlan = Decide.plan(.turn(turn, answers, moment: .pause, previous: nil), board, t,
                                    channels: channels)
            for line in answers.probabilityLines("pause") { trace(line + " op=\(requestFrame.operationID)") }
            if let line = answers.presentationLine("pause") { trace(line + " op=\(requestFrame.operationID)") }
            if let line = Decide.typedNoiseLine(turn, answers) { trace(line + " op=\(requestFrame.operationID)") }
        }
        let partsIsland = Self.partsIsland(of: pausePlan, board: board) ?? Self.skillPartsIsland(board)
        if let partsIsland {
            input.board?.partsOf = partsIsland
            trace("place walk: names_part and which_part ride on the final call about \(partsIsland.traceName) "
                  + "op=\(requestFrame.operationID)")
        }
        // App-decided plans (guide tour, clicks, workflows) start at once with no final call; the voice-only plan is never started on.
        let deterministic = Decide.plan(.turn(turn, nil, moment: .app, previous: nil), board, t,
                                        channels: channels)
        var keptWhileDrawing = false
        if case .keptAsContext = deterministic.drawingSpeech { keptWhileDrawing = true }
        let decidedAlone = board.guideLine != nil || turn.source == .click
            || (board.caret == nil && deterministic.intent != .answer && !keptWhileDrawing)
        var ctx = TurnContext(request: requestFrame, utterance: utterance, turn: turn, board: board,
                              baseContext: baseContext, context: assembledContext, fileRefs: fileRefs,
                              anchor: anchor, anchorText: anchor == nil ? nil : arrival?.context,
                              speculativeOn: speculativeOn, thresholds: t)
        ctx.passages = taken?.passages ?? []
        ctx.earlyBoardMemory = earlyMemory
        if decidedAlone {
            early?.task.cancel()
            trace("plan decided from the board and words alone; no Jev call op=\(requestFrame.operationID)")
            ctx.questionDropped = Self.questionDropped(lastReplyAsked: lastAsked,
                                                       plan: deterministic, answers: nil)
            TurnStages.stamp("plan", stagesOp)
            return handoff(deterministic, late: nil, ctx, heldAsk: heldAsk)
        }
        if let pausePlan, !Decide.mayActEarly(pausePlan) {
            await record(pausePlan, ctx, push: push, held: true)
        }
        let needsFinal = pausePlan.map {
            Decide.needsFinalCheck(partial: pauseAnswer?.partial ?? "", final: utterance, plan: $0)
        } ?? true
        let trace = self.trace
        // Reuse the early final call when it asks what this one would.
        let reused = needsFinal && partsIsland == nil ? early : nil
        if reused == nil { early?.task.cancel() }
        if let reused {
            let lead = reused.startedAt.duration(to: .now)
            trace("jev final call reused: started on the final words "
                  + "\(lead.components.seconds * 1_000 + lead.components.attoseconds / 1_000_000_000_000_000)ms "
                  + "before the request reached Decide op=\(requestFrame.operationID)")
        }
        let finalAnswers: Task<JevAnswers?, Never>? = needsFinal ? router.map { router in
            let input = input
            return Task {
                do {
                    let answers: JevAnswers?
                    if let reused {
                        var early: JevAnswers?
                        do {
                            early = try await reused.task.value
                        } catch {
                            early = try await router.finalAfterEarlyFailed(input, error: error)
                        }
                        // A drawing period that started after the early call was not on its board, so ask again.
                        if drawingSpeechTurn, early?.drawingSpeech == nil {
                            trace("jev final call asked again: drawing_speech was not on the early call "
                                  + "op=\(input.operationID.map { "\($0)" } ?? "-")")
                            early = try await router.jevAnswers(.final, input)
                        }
                        answers = early
                    } else {
                        answers = try await router.jevAnswers(.final, input)
                    }
                    for line in answers?.probabilityLines("final") ?? [] {
                        trace(line + " op=\(input.operationID.map { "\($0)" } ?? "-")")
                    }
                    if let line = answers?.presentationLine("final") {
                        trace(line + " op=\(input.operationID.map { "\($0)" } ?? "-")")
                    }
                    if let line = Decide.typedNoiseLine(turn, answers) {
                        trace(line + " op=\(input.operationID.map { "\($0)" } ?? "-")")
                    }
                    if speculativeOn {
                        trace(SpeculativeTurnRouter.comparison(pauseAnswer, final: answers, utterance: utterance,
                                                               decidedAt: ContinuousClock.now,
                                                               operationID: input.operationID))
                    }
                    guard var answers else { return nil }
                    if answers.needsBoardMemory == nil { answers.needsBoardMemory = earlyMemory }
                    // Noted here so the early final call counts too when it is used.
                    if let operationID = input.operationID, let kind = answers.turnKind?.value {
                        ProductTurns.noteTurnKind(operationID, kind.rawValue)
                    }
                    return answers
                } catch {
                    trace("turn router failed; planning without answers — \(error.localizedDescription)")
                    TraceEvents.decision("turn_error", ["stage": .string("jev_router"), "reason": .string(TraceEvents.reason(error))])
                    return nil
                }
            }
        } : nil

        if finalAnswers == nil, let kind = pauseAnswer?.answers?.turnKind?.value {
            ProductTurns.noteTurnKind(requestFrame.operationID, kind.rawValue)
        }

        // The voice never waits on Jev for what the pause plan made; else it waits up to the cap,
        // then `jevFailCap`, then asks to say it again.
        TurnStages.stamp("plan", stagesOp)
        let started: Decide.TurnPlan
        var startedOnFinal = false
        var startedOnPause = false
        var startedAnswers = pausePlan == nil ? nil : pauseAnswer?.answers
        let operationID = requestFrame.operationID
        func sayAgain(_ reason: String) -> Decide.TurnPlan {
            trace("jev \(reason); the voice asks to say it again op=\(operationID)")
            startedAnswers = nil
            if keptWhileDrawing { return deterministic }
            return Decide.sayAgainPlan(turn, board: board, t: t, channels: self.channels, reason: reason)
        }
        if let pausePlan, Decide.mayActEarly(pausePlan) {
            started = pausePlan
            startedOnPause = true
        } else if let finalAnswers {
            var cap = board.caret != nil || board.writingFocus != nil ? t.caretWaitCap : t.finalWaitCap
            if drawingSpeechTurn { cap = max(cap, Self.drawingSpeechWaitCap) }
            var capReason = ""
            if case .guide? = board.pendingOffer?.kind, Self.guideQuestionWaitCap > cap {
                cap = Self.guideQuestionWaitCap
                capReason = " reason=guide_question"
                trace("jev wait cap=\(cap) reason=guide_question op=\(operationID)")
            }
            func planned(_ answers: JevAnswers) -> Decide.TurnPlan {
                startedOnFinal = true
                startedAnswers = answers
                return Decide.plan(.turn(turn, answers, moment: .final, previous: pausePlan), board, t,
                                   channels: self.channels)
            }
            let first = await Deadline.race(.milliseconds(Int(cap * 1000))) { await finalAnswers.value }
            if case let .value(answers?) = first {
                started = planned(answers)
            } else if let pausePlan {
                trace("jev final answers not in within \(cap)s; the voice starts on the pause plan\(capReason) "
                      + "op=\(operationID)")
                recordedPlans?.versions.remove(pausePlan.version)
                started = pausePlan
                startedOnPause = true
            } else if case .value(nil) = first {
                started = sayAgain("failed")
            } else {
                let waited = finalWordsAt.duration(to: .now)
                let left = Self.jevFailCap - (Double(waited.components.seconds)
                    + Double(waited.components.attoseconds) / 1e18)
                trace("jev not back within \(cap)s and no pause plan; waiting up to \(Self.jevFailCap)s after the "
                      + "final words\(capReason) op=\(operationID)")
                let second = await Deadline.race(.milliseconds(max(0, Int(left * 1000)))) { await finalAnswers.value }
                switch second {
                case let .value(answers?): started = planned(answers)
                case .value(nil): started = sayAgain("failed")
                case .failed, .timedOut: started = sayAgain("not back within \(Self.jevFailCap)s")
                }
            }
        } else if let pausePlan {
            recordedPlans?.versions.remove(pausePlan.version)
            started = pausePlan
            startedOnPause = true
        } else {
            started = sayAgain("has no route")
        }
        TurnStages.stamp("wait_final", stagesOp)
        Self.noteGuideTourAnswers(board: board, answers: startedAnswers, requestFrame.operationID)
        guard !Task.isCancelled else {
            finalAnswers?.cancel()
            return nil
        }
        let router = self.router
        let blockInput = input
        let ride = partsIsland.flatMap { root in
            finalAnswers.map { task in PartRide(root: root, answers: { await task.value }) }
        }
        var refined = Decide.walkingShownLoop(
            await Self.placeWalk(started, board: board, words: utterance, answers: startedAnswers,
                                 input: blockInput, router: router, ride: ride, trace: trace), board: board)
        TurnStages.stamp("place_walk", stagesOp)
        Self.traceDecisions(refined, answers: startedAnswers)
        // On a project question before Jev's coverage answers, the voice says a holding line; the
        // final plan decides.
        let replaced = refined
        let coverageHolds = finalAnswers != nil
            && Self.holdsForCoverage(refined, answers: startedAnswers, earlyMemory: earlyMemory, turn: turn,
                                     board: board, t: t)
        // A turn sending the laser screenshot is slow (first sound p50 4.3 s), so the voice holds as the coverage hold does.
        let laserHolds = finalAnswers != nil && !coverageHolds && !refined.holdsForFinal
            && Self.holdsForLaserImage(refined, turn: turn, board: board)
        let holds = coverageHolds || laserHolds
        if laserHolds {
            refined = Self.holdingPlan(refined)
            trace("holding line reason=laser_image op=\(requestFrame.operationID)")
        }
        if coverageHolds {
            refined = Self.holdingPlan(refined)
            trace("[canvas] coverage gate op=\(requestFrame.operationID) coverage=unanswered "
                  + "answer_in_context=unanswered cut=\(t.answerInContextCut) "
                  + "about_project=needs_board_memory=\(((earlyMemory ?? 0) * 100).rounded() / 100) action=hold")
        }
        TurnStages.stamp("hold_check", stagesOp)
        // A final plan that changes what Canvas does is appended; the speaking voice is never
        // interrupted.
        let channels = self.channels
        let appendsLate = holds
        let comparesLate = startedOnPause && !appendsLate
        let outcome: Task<(inForce: Decide.TurnPlan, whole: Decide.TurnPlan?), Never>? =
            !(appendsLate || comparesLate) ? nil : finalAnswers.map { task in
            Task {
                let answers = Self.lateAnswers(await task.value, after: replaced, t: t)
                if comparesLate, answers == nil {
                    trace("late final plan has no answers; continuing on the pause plan op=\(operationID)")
                    return (replaced, nil)
                }
                let final = await Self.finalShowPlan(turn, answers: answers, board: board, t: t, channels: channels,
                                                     previous: replaced, words: utterance, input: blockInput,
                                                     router: router, ride: ride, trace: trace)
                guard comparesLate else { return (final, nil) }
                guard let differs = Self.lateDifference(pause: replaced, final: final) else {
                    trace("late final plan matches the pause plan; continuing op=\(operationID)")
                    return (replaced, nil)
                }
                trace("late final plan used: differs from the pause plan (\(differs)) op=\(operationID)")
                return (Self.keepingPause(replaced, in: final), final)
            }
        }
        let late: Task<Decide.TurnPlan, Never>? = outcome.map { made in Task { await made.value.inForce } }
        ctx.lateWhole = comparesLate ? outcome.map { made in Task { await made.value.whole } } : nil
        // The guide tour's own block holds the question while it speaks.
        ctx.questionDropped = !refined.guideSpeaks && !(board.guideTour && board.guideHoldsSideEffects)
            && Self.questionDropped(lastReplyAsked: lastAsked, plan: refined, answers: startedAnswers)
        if ctx.questionDropped {
            trace("voice question still open: the turn does not answer it op=\(requestFrame.operationID)")
        }
        ctx.lateKeepsPause = comparesLate && late != nil
        var decided = handoff(refined, late: late, ctx, heldAsk: heldAsk)
        // The explain-facts call starts once answers say it is an answer turn; the voice never
        // waits for it.
        if let router {
            let appended = appendsLate ? finalAnswers : nil
            var firstAnswers = appendsLate ? nil : startedAnswers
            if !startedOnFinal, !appendsLate {
                firstAnswers?.requestIntelligible = nil
                firstAnswers?.requestFinished = nil
                if firstAnswers?.needsBoardMemory == nil { firstAnswers?.needsBoardMemory = earlyMemory }
            }
            let first = firstAnswers
            let previous: Decide.TurnPlan? = startedOnFinal ? pausePlan : appendsLate ? replaced : nil
            let moment: Decide.PlanSource = startedOnFinal || appendsLate ? .final : .pause
            if appended != nil || first != nil {
                decided.facts = Self.explainFacts(router: router, input: blockInput, turn: turn, board: board, t: t,
                                                  channels: channels, moment: moment, previous: previous,
                                                  answers: { if let appended { await appended.value } else { first } })
            }
        }
        return decided
    }

    /// Labels and numbers only, never the words.
    static func traceDecisions(_ plan: Decide.TurnPlan, answers: JevAnswers?) {
        let floor = PresentationSkill.confidenceFloor
        var skill: [String: ProductEventValue] = [:]
        if let decided = plan.authorSkill {
            skill = ["pack": .string(PresentationSkill.normalisedID(decided)), "why": .string("decide")]
        } else if let pick = answers?.skill, pick.confidence >= floor {
            skill = ["pack": .string(PresentationSkill.normalisedID(pick.value)), "why": .string("jev_pick"),
                     "confidence": .double((pick.confidence * 100).rounded() / 100)]
        } else if let pick = answers?.skill {
            skill = ["pack": .string("none"), "why": .string("below_floor"), "picked": .string(PresentationSkill.normalisedID(pick.value)),
                     "confidence": .double((pick.confidence * 100).rounded() / 100)]
        } else {
            skill = ["pack": .string("none"), "why": .string(answers == nil ? "no_answers" : "unanswered")]
        }
        TraceEvents.decision("skill_selected", skill)
        let kinds = plan.pieces.map { String(describing: $0.content).lowercased() }
        let place: String
        if plan.explanation?.place == .whiteboard || plan.packWalk != nil || plan.pieces.contains(where: { $0.drawing != nil }) {
            place = "whiteboard"
        } else if plan.explanation?.place == .island || plan.authorSkill != nil || kinds.contains(where: { $0.contains("island") }) {
            place = "island"
        } else {
            place = "none"
        }
        var chosen: [String: ProductEventValue] = ["kind": .string(place), "pieces": .int(plan.pieces.count),
                                                   "walk": .bool(plan.walk != nil || plan.packWalk != nil)]
        if let way = plan.explanation?.main { chosen["way"] = .string(way.rawValue) }
        TraceEvents.decision("plan_chosen", chosen)
    }

    static func explainFacts(router: any VoiceTurnRouting, input: VoiceTurnRoutingInput, turn: Decide.Turn,
                             board: Decide.BoardState, t: Decide.Thresholds, channels: Decide.ChannelRegistry,
                             moment: Decide.PlanSource, previous: Decide.TurnPlan?,
                             answers: @escaping @Sendable () async -> JevAnswers?) -> ExplainFactsWait {
        ExplainFactsWait {
            guard let first = await answers(), first.turnKind?.value == .respond else {
                return ExplainFacts(plan: nil, milliseconds: 0, passed: false)
            }
            let clock = ContinuousClock()
            let startedAt = clock.now
            let facts = try? await router.jevAnswers(.explain, input)
            let took = startedAt.duration(to: clock.now)
            let milliseconds = Int(took.components.seconds * 1_000
                                   + took.components.attoseconds / 1_000_000_000_000_000)
            guard let facts else { return ExplainFacts(plan: nil, milliseconds: milliseconds, passed: false) }
            let merged = first.addingExplainFacts(facts)
            let selection = Decide.selectExplainWay(merged, namedWhiteboard: false,
                                                    explanationNeed: merged.presentation?.explanationNeed, t: t)
            let process = merged.answerShape.map { $0.value == .process && $0.confidence >= t.choiceConfidenceFloor }
            let passed = process == true
                || (Decide.asksHowOrWhy(merged, t: t) && selection.mainU >= t.explainWayGate)
            let plan = Decide.plan(.turn(turn, merged, moment: moment, previous: previous), board, t, channels: channels)
            // This call's way answers own the picture kind.
            return ExplainFacts(plan: plan.explanation != nil ? plan : nil, milliseconds: milliseconds, passed: passed,
                                facts: facts)
        }
    }

    /// Hold a whole spoken answer when the early `needs_board_memory` says the question is about
    /// this project.
    static func holdsForCoverage(_ plan: Decide.TurnPlan, answers: JevAnswers?, earlyMemory: Double?,
                                 turn: Decide.Turn, board: Decide.BoardState, t: Decide.Thresholds) -> Bool {
        guard let earlyMemory, earlyMemory >= t.needsBoardMemory,
              plan.isSpokenOnlyAnswer, plan.voiceBudget == .full,
              turn.source != .click, !Decide.isBareReply(turn.text),
              board.caret == nil, board.writingFocus == nil else { return false }
        return plan.source == .pause && answers?.contextCoverage == nil
    }

    static func holdsForLaserImage(_ plan: Decide.TurnPlan, turn: Decide.Turn,
                                   board: Decide.BoardState) -> Bool {
        board.laserSendsImage && turn.source != .click && !Decide.isBareReply(turn.text)
            && plan.isSpokenOnlyAnswer && plan.voiceBudget == .full
    }

    static func holdingPlan(_ plan: Decide.TurnPlan) -> Decide.TurnPlan {
        var held = plan
        held.pieces = [Decide.Piece(id: "voice", channel: plan.pieces.first?.channel ?? Decide.StandardChannel.voice.id,
                                    content: .line(Decide.Line.lookingAtIt))]
        held.voiceBudget = .none
        held.holdsForFinal = true
        return held
    }

    /// Free voice text, the version and the source do not count as a change.
    static func lateDifference(pause: Decide.TurnPlan, final: Decide.TurnPlan) -> String? {
        var differs: [String] = []
        if pause.intent.traceName != final.intent.traceName {
            differs.append("intent \(pause.intent.traceName)→\(final.intent.traceName)")
        }
        if pause.placement != final.placement {
            differs.append("placement \(pause.placement.traceName)→\(final.placement.traceName)")
        }
        // A drawing and its steps are two pieces on the whiteboard channel, not one piece twice.
        func pieces(_ plan: Decide.TurnPlan) -> [String] {
            plan.pieces.filter { !$0.isSpoken }.map { piece in
                "\(piece.channel):\(piece.id.split(separator: ":").first.map(String.init) ?? piece.id)"
                    + "@\(piece.target?.traceName ?? "new")"
            }.sorted()
        }
        if pieces(pause) != pieces(final) {
            differs.append("pieces \(pieces(pause))→\(pieces(final))")
        }
        let pauseActions = pause.actions.map(\.traceName).sorted()
        let finalActions = final.actions.map(\.traceName).sorted()
        if pauseActions != finalActions {
            differs.append("actions \(pauseActions)→\(finalActions)")
        }
        // A final-plan question, a different voice budget or a different fixed line is a change; free voice text is not.
        let pauseOffer = pause.offer?.kind.traceName ?? "none"
        let finalOffer = final.offer?.kind.traceName ?? "none"
        if pauseOffer != finalOffer {
            differs.append("offer \(pauseOffer)→\(finalOffer)")
        }
        if pause.voiceBudget != final.voiceBudget {
            differs.append("budget \(pause.voiceBudget.traceName)→\(final.voiceBudget.traceName)")
        }
        func lines(_ plan: Decide.TurnPlan) -> [String] {
            plan.pieces.compactMap { if case let .line(text) = $0.content { text } else { nil } }
        }
        if lines(pause) != lines(final) {
            differs.append("line \(lines(pause))→\(lines(final))")
        }
        return differs.isEmpty ? nil : differs.joined(separator: "; ")
    }

    /// The revision adds only what the pause plan lacked and withdraws nothing it started.
    static func keepingPause(_ pause: Decide.TurnPlan, in final: Decide.TurnPlan) -> Decide.TurnPlan {
        var kept = final
        // No piece or action is added twice.
        var pieceIDs = Set<String>()
        kept.pieces = (final.pieces + pause.pieces.filter { !$0.isSpoken }).filter { pieceIDs.insert($0.id).inserted }
        var actions: [Decide.Action] = []
        for action in final.actions + pause.actions where !actions.contains(action) { actions.append(action) }
        kept.actions = actions
        // A walk or island the pause plan started stays; the final plan never withdraws it.
        kept.walk = pause.walk ?? final.walk
        if pause.placement != .none { kept.placement = pause.placement }
        return kept
    }

    /// A clear work, edit or reply reading replaces a fallback question even when `request_intelligible` is low (seen: do_work 0.88, intelligible 0.4).
    static func lateAnswers(_ answers: JevAnswers?, after started: Decide.TurnPlan,
                            t: Decide.Thresholds) -> JevAnswers? {
        guard var answers, started.actions.isEmpty,
              started.pieces.allSatisfy({ if case .line(Decide.Line.addOrChange) = $0.content { true } else { false } }),
              !started.pieces.isEmpty,
              let kind = answers.turnKind, kind.confidence >= t.choiceConfidenceFloor,
              kind.value == .edit || kind.value == .respond
                  || (kind.value == .doWork && (answers.needsWork ?? 0) >= t.needsWork)
        else { return answers }
        answers.requestIntelligible = nil
        return answers
    }

    private func handoff(_ plan: Decide.TurnPlan, late: Task<Decide.TurnPlan, Never>?,
                         _ ctx: TurnContext, heldAsk: UUID?) -> DecidedTurn {
        answerHeldAsk(plan, heldAsk: heldAsk, turn: ctx.turn)
        // A dropped late plan answers nothing.
        let watched = late.map { task in
            Task { [weak self] () -> Decide.TurnPlan in
                let made = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
                if !Task.isCancelled {
                    await self?.answerHeldAsk(made, heldAsk: heldAsk, turn: ctx.turn)
                }
                return made
            }
        }
        return DecidedTurn(plan: plan, late: watched, context: ctx,
                           recorded: recordedPlans?.turn == ctx.operationID ? recordedPlans : nil,
                           lastVersion: lastVersion?.turn == ctx.operationID ? lastVersion : nil)
    }

    /// A plan answering the ask Decide read answers it once handed off, or the next yes repeats it. Said, typed and
    /// pressed answers all end here.
    private func answerHeldAsk(_ plan: Decide.TurnPlan, heldAsk: UUID?, turn: Decide.Turn) {
        applyDrawDecline(plan, turn: turn.id)
        guard let reply = plan.answersOffer, let heldAsk, let held = TurnRecords.ask(id: heldAsk)?.held else { return }
        let pressed = turn.pressed.flatMap { $0.askID == heldAsk ? $0.actionID : nil }
        let actionID = pressed ?? held.ask.actionID(for: reply)
        guard TurnRecords.answer(askID: heldAsk, actionID: actionID, source: turn.source) else { return }
        trace("held offer answered: \(reply.rawValue) action=\(actionID) op=\(turn.id)")
    }

    private func applyDrawDecline(_ plan: Decide.TurnPlan, turn: UUID) {
        switch plan.drawDecline {
        case let .record(subject)?:
            drawDeclinedSubject = subject
            trace("ask draw decline recorded subject=\"\(subject.prefix(60))\" op=\(turn)")
        case .expire?:
            guard drawDeclinedSubject != nil else { return }
            drawDeclinedSubject = nil
            trace("ask draw decline expired reason=continues_subject_new op=\(turn)")
        case nil:
            break
        }
    }

    struct PartRide: Sendable {
        let root: Address
        let answers: @Sendable () async -> JevAnswers?
    }

    static func partsIsland(of pausePlan: Decide.TurnPlan?, board: Decide.BoardState) -> Address? {
        guard let pausePlan, case let .show(root) = pausePlan.intent, root.part == nil,
              board.places.contains(where: { $0.address == root && $0.kind == .island }) else { return nil }
        return root
    }

    static func skillPartsIsland(_ board: Decide.BoardState) -> Address? {
        // A document being edited keeps `which_part` for its own blocks.
        guard let held = board.skillIsland, !held.drawn.isEmpty, board.editTarget == nil, board.caret == nil,
              board.unsentBriefs.isEmpty,
              board.places.contains(where: { $0.address == Address(surface: held.surface) }) else { return nil }
        return Address(surface: held.surface)
    }

    static func finalShowPlan(_ turn: Decide.Turn, answers: JevAnswers?, board: Decide.BoardState,
                              t: Decide.Thresholds, channels: Decide.ChannelRegistry, previous: Decide.TurnPlan,
                              words: String, input: VoiceTurnRoutingInput, router: (any VoiceTurnRouting)?,
                              ride: PartRide?, trace: @escaping @Sendable (String) -> Void) async -> Decide.TurnPlan {
        let final = Decide.plan(.turn(turn, answers, moment: .final, previous: previous), board, t, channels: channels)
        let walked = await placeWalk(final, board: board, words: words, answers: answers, input: input,
                                     router: router, ride: ride, trace: trace)
        let settled = Decide.PlaceWalk.settle(pause: previous, final: walked)
        if settled != walked, let pick = settled.showPick {
            trace("place walk: the final plan's weak pick does not replace the pause plan's; "
                  + "\(settled.shownTarget?.traceName ?? "-") stays, \(pick.traceName)")
        }
        let placed = Decide.settlePlacement(pause: previous, final: settled)
        if placed != settled {
            trace("placement: the final plan's guess does not replace the pause plan's "
                  + "\(previous.placementPick?.traceName ?? "-")")
        } else if previous.placement != settled.placement {
            trace("placement: the final plan replaces the pause plan's placement="
                  + "\(previous.placement.traceName) with \(settled.placement.traceName)"
                  + " \(settled.placementPick?.traceName ?? "")")
        }
        return Decide.walkingShownLoop(placed, board: board)
    }

    /// A named diagram, table or list the island has exactly one of is picked in code; otherwise Jev's `names_part`/`which_part`, with no time cut.
    static func placeWalk(_ plan: Decide.TurnPlan, board: Decide.BoardState, words: String, answers: JevAnswers?,
                          input: VoiceTurnRoutingInput, router: (any VoiceTurnRouting)?, ride: PartRide? = nil,
                          trace: @escaping @Sendable (String) -> Void) async -> Decide.TurnPlan {
        guard case let .show(root) = plan.intent, root.part == nil,
              board.places.contains(where: { $0.address == root && $0.kind == .island }) else { return plan }
        let wanted = Decide.BoardState.Structure.named(in: words)
        func holdsWanted(_ surface: Address) -> Bool {
            guard let wanted else { return true }
            return board.places.contains { $0.address.surface == surface.surface && $0.structure == wanted }
        }
        func refined(_ to: Address, _ pick: Decide.ShowPick) -> Decide.TurnPlan {
            var plan = Decide.PlaceWalk.refine(plan, from: root, to: to)
            plan.pick = pick
            return plan
        }
        func pick(on island: Address) async -> (Address, Decide.ShowPick) {
            if let wanted, let one = Decide.PlaceWalk.oneOfAKind(wanted, in: island, board: board) {
                trace("place walk: the words name a \(wanted.rawValue) and \(island.traceName) has one; "
                      + "\(one.traceName) picked without Jev")
                return (one, Decide.ShowPick(.strong, "the one \(wanted.rawValue) on the island, named in the words"))
            }
            return await walkInto(island, board: board, input: input, router: router, ride: ride, trace: trace)
        }
        if holdsWanted(root) {
            let (found, why) = await pick(on: root)
            return refined(found, why)
        }
        guard let wanted else { return plan }
        if let key = answers?.targetRunnerUp, let other = board.place(key: key), other.kind == .island,
           other.address != root, holdsWanted(other.address) {
            trace("place walk: \(root.traceName) holds no \(wanted.rawValue); trying the runner-up \(other.address.traceName)")
            let (found, why) = await pick(on: other.address)
            return refined(found, why)
        }
        let only = Decide.PlaceWalk.structures(wanted, board: board)
        guard only.count == 1 else { return plan }
        trace("place walk: \(root.traceName) holds no \(wanted.rawValue); showing the only one on the board, "
              + only[0].traceName)
        return refined(only[0], Decide.ShowPick(.strong, "the only \(wanted.rawValue) on the board, named in the words"))
    }

    static func walkInto(_ root: Address, board: Decide.BoardState, input: VoiceTurnRoutingInput,
                         router: (any VoiceTurnRouting)?, ride: PartRide? = nil,
                         trace: @escaping @Sendable (String) -> Void) async -> (Address, Decide.ShowPick) {
        let whole = (root, Decide.ShowPick(.weak, "whole island"))
        guard !Decide.PlaceWalk.partOptions(under: root, board: board).isEmpty else { return whole }
        let started = Date()
        var answers: JevAnswers?
        var via = "the final call"
        if let ride, ride.root == root {
            answers = await ride.answers()
        }
        if answers?.namesPart == nil, let router {
            via = "its own call"
            var asked = input
            var narrowed = board
            narrowed.partsOf = nil
            narrowed.placeStep = root
            narrowed.drawingPeriod = false
            asked.board = narrowed
            let call = asked
            answers = try? await router.jevAnswers(.final, call)
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let answers, let names = answers.namesPart else {
            trace("place walk: no part answer after \(ms)ms; \(root.traceName) stays")
            return (root, Decide.ShowPick(.weak, "whole island, no part answer"))
        }
        for line in answers.probabilityLines("part") where line.contains("which_part") { trace(line) }
        guard let found = Decide.PlaceWalk.namedPart(answers, under: root, board: board) else {
            trace("place walk: names_part=\(names) via \(via) after \(ms)ms; the whole of \(root.traceName) stays")
            return (root, Decide.ShowPick(.weak, "whole island, names_part=\(names)"))
        }
        let confidence = answers.whichPart?.confidence ?? 0
        trace("place walk: which_part named \(found.traceName) (names_part=\(names), which_part@\(confidence)) "
              + "via \(via) after \(ms)ms")
        return (found, Decide.ShowPick(.strong, "which_part named it, names_part=\(names)"))
    }

    static func questionDropped(lastReplyAsked: Bool, plan: Decide.TurnPlan, answers: JevAnswers?) -> Bool {
        guard lastReplyAsked, plan.answersOffer == nil else { return false }
        if case .offerReply = plan.intent { return false }
        return answers?.turnKind?.value != .answerToOffer
    }

    private func record(_ plan: Decide.TurnPlan, _ ctx: TurnContext, push: Push, held: Bool = false) async {
        if recordedPlans?.turn != ctx.operationID { recordedPlans = (ctx.operationID, []) }
        guard recordedPlans?.versions.insert(plan.version).inserted == true else { return }
        if lastVersion?.turn != ctx.operationID || plan.version > (lastVersion?.version ?? 0) {
            lastVersion = (ctx.operationID, plan.version)
        }
        // The browsing switch's state on every plan line.
        trace(plan.traceLine + (held ? " held" : "") + " web_browsing=\(browsesWebByVoice() ? "on" : "off")"
              + " op=\(ctx.operationID)")
        if let released = plan.guideReleasedWork {
            trace("guide hold released work stop=features \(released) version=\(plan.version) op=\(ctx.operationID)")
        }
        if let held = plan.guideHeldWork {
            trace("guide hold dropped \(held) stop=\(ctx.board.guideHoldsSideEffects ? "features" : "tour")"
                  + " version=\(plan.version) op=\(ctx.operationID)")
        }
        Self.noteGuideTourPlan(plan, ctx.operationID)
        ctx.record(plan)
        await push(TurnPlanFrame(plan: plan, turnID: ctx.operationID, held: held))
    }

    /// Trace names only, never words.
    static func noteGuideTourPlan(_ plan: Decide.TurnPlan, _ operationID: UUID) {
        let guide = plan.actions.first { if case .guide = $0 { true } else { false } }
        guard plan.guideHeldWork != nil || guide != nil else { return }
        var attributes: [String: ProductEventValue] = ["guide.plan_version": .int(plan.version)]
        if let held = plan.guideHeldWork { attributes["guide.held_work"] = .string(held) }
        if let guide {
            attributes["guide.answer"] = .string(guide.traceName)
            attributes["guide.answer_only"] = .bool(true)
        }
        TurnTracing.note(operationID, attributes)
    }

    static func noteGuideTourAnswers(board: Decide.BoardState, answers: JevAnswers?, _ operationID: UUID) {
        guard board.guideTour else { return }
        var attributes: [String: ProductEventValue] = ["guide.tour": .bool(true),
                                                       "guide.jev_answered": .bool(answers != nil)]
        if case let .guide(question)? = board.pendingOffer?.kind {
            attributes["guide.question"] = .string(question.kind.rawValue)
        }
        if let accepts = answers?.acceptsPendingOffer { attributes["guide.accepts_pending_offer"] = .double(accepts) }
        if let choice = answers?.offerChoice {
            attributes["guide.offer_choice"] = .string(choice.value)
            attributes["guide.offer_choice_confidence"] = .double(choice.confidence)
        }
        if let kind = answers?.turnKind {
            attributes["guide.turn_kind"] = .string(kind.value.rawValue)
            attributes["guide.turn_kind_confidence"] = .double(kind.confidence)
        }
        if let control = answers?.controlKind {
            attributes["guide.control_kind"] = .string(control.value.rawValue)
            attributes["guide.control_kind_confidence"] = .double(control.confidence)
        }
        if let action = answers?.taskAction {
            attributes["guide.task_action"] = .string(action.value.rawValue)
            attributes["guide.task_action_confidence"] = .double(action.confidence)
        }
        TurnTracing.note(operationID, attributes)
    }

    // MARK: - What the reply hands back

    /// Order matters: held offer, file scoring, then history and previous turn.
    public func finish(_ done: TurnFinished) async {
        canvasRepeats.formUnion(done.canvasRepeats)
        switch done.offer {
        case let .hold(offer)?:
            hold(offer)
            // A barge-in counted after the reply held the offer cut its line.
            if interruptions > offer.epoch { cut(offer) }
        case nil:
            break
        }
        if let input = done.fileScoring, let router { startFileScoring(router: router, input: input) }
        if let end = done.end {
            if !end.said.isEmpty {
                speculativeHistory.append(ConversationMessage(role: .assistant, text: end.said))
            }
            await prefetch?.setPreviousTurn(end.utterance + "\n" + String(end.said.prefix(500)))
        }
        if let line = done.lateLine {
            speculativeHistory.append(ConversationMessage(role: .assistant, text: line))
        }
    }

    // MARK: - What the reply asks

    public func currentTurn() -> UUID? { currentTurnID }

    public func activity() -> DecideActivity {
        DecideActivity(currentTurnID: currentTurnID, speaking: speaking, lastPlaybackEnd: lastPlaybackEnd,
                       lastActivity: lastActivity)
    }

    public func recalledFiles(_ found: [BoardFile]) -> [BoardFile] {
        if !found.isEmpty { filesInPlay.admit(found) }
        return filesInPlay.files
    }

}
