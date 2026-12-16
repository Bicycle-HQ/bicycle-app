import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard
import VoiceTurn

// Cancellation arrives as `URLError(.cancelled)`, not `CancellationError`: classify by `Task.isCancelled` and push nothing further.
// A real failure pushes `LLMResponseEndFrame(stopReason: "error")` before `OutcomeFrame(.failed)`, so the chunker flushes first.
public actor ReplyProcessor {
    private let sender: any VoiceStreaming
    private let credential: VoiceCredential
    private let model: String
    private let context: @Sendable () -> VoiceContext.Assembled
    private let retriever: (any BoardRetrieving)?
    private var startedIslands: (turn: UUID, visuals: [String: PendingVisual])?
    private let recallBudget: Duration
    private let recallLateWindow: Duration
    private let router: (any VoiceTurnRouting)?
    private let planner: @Sendable (Decide.DecideInput, Decide.BoardState, Decide.Thresholds,
                                    Decide.ChannelRegistry) -> Decide.TurnPlan
    public typealias LoopListDrawer = @Sendable ([String], Decide.TurnPlan, Decide.Turn, Decide.BoardState,
                                                 Decide.Thresholds, Decide.ChannelRegistry) -> Decide.TurnPlan?
    private let loopListDrawing: LoopListDrawer?
    private let holdsUnspokenTail: Bool
    private let speechChunker: SpokenFilterConfig.Chunker
    private let trace: @Sendable (String) -> Void
    private let cueTable: (@Sendable (TurnAnchor?, Bool) -> CueTable?)?
    private let boardStateProvider: any BoardStateProvider
    private let staging: any PlanStaging
    private let channels: Decide.ChannelRegistry
    /// The pipeline has a speaker; a text-only board shows every line instead.
    private let speaks: Bool
    /// The board this pipeline speaks for.
    private let boardID: UUID?
    private let presenter: (@Sendable (PresentationRequest) async -> Void)?
    private let browserTabs: (any BrowserTabVoicing)?

    private var interruptions = 0
    /// The turn that already waited for the rest of its request; a turn waits once.
    private var restWaitedTurn: UUID?

    static let listSpokenLimit = 3

    static func listCompletion(_ items: [String]) -> String {
        let clean = items.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:")) }.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return "I'll go through them if you want." }
        guard clean.count <= listSpokenLimit else {
            return "There are \(clean.count) of them; ask and I'll go through them one by one."
        }
        let joined = clean.count == 1 ? clean[0]
            : clean.dropLast().joined(separator: ", ") + " and " + clean[clean.count - 1]
        return (clean.count == 1 ? "It is " : "They are ") + joined + "."
    }
    static func loopListCompletion(_ items: [String], place: String?) -> String {
        let clean = items.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " .,;:")) }.filter { !$0.isEmpty }
        guard clean.count > listSpokenLimit else { return listCompletion(items) }
        let first = clean.prefix(listSpokenLimit)
        let named = first.dropLast().joined(separator: ", ") + " and " + (first.last ?? "")
        return "The first three are \(named); "
            + (place.map { "the rest are on the \($0)." } ?? "and \(clean.count - listSpokenLimit) more.")
    }
    private var exampleOp: UUID?
    /// The example writer waits for the voice's whole opening (correctness over latency).
    private var sceneFeed: ExampleSceneFeed?
    /// How long the writer waits for the voice's opening before it starts without it.
    static let sceneWaitSeconds: TimeInterval = 15
    private struct PendingPicture {
        var turn: ShapedTurn
        var pieces: [Presentation]
        var gist: String
        var reply: String
    }
    private var pendingPictures: [UUID: PendingPicture] = [:]
    public nonisolated let spokenReplies = ReplyTextLedger()
    private var lastVersion: (turn: UUID, version: Int)?
    private var lastAppliedLine: String?

    private var canvasRepeats: Set<String> = []
    private var noiseTurns: Set<String> = []

    private var shaped: ShapedTurn?

    /// The next piece of the same turn waits for this one.
    private var presentChain: (turn: UUID, task: Task<Void, Never>)?

    private var recordedPlans: (turn: UUID, versions: Set<Int>)?

    /// A barge-in-cut call may still run when the next starts; each writes and clears only its own entry.
    private var turnResults: [UUID: TurnFinished] = [:]
    private var turnQueries: [UUID: DecideQueries] = [:]
    private var factsWaits: [UUID: ExplainFactsWait] = [:]
    /// Drawings the explain facts added before the voice started; the person did not ask for them.
    private var explainAdded: (turn: UUID, ids: Set<String>)?

    /// Past this, the reply ends on the plan in force and the final plan arrives as its own revision (`lateRevision`).
    public static let defaultLateWait: Duration = .milliseconds(1_500)
    public static let defaultLateMaxAge: Duration = .seconds(4)
    /// Matches the explain-facts call's own timeout (`sideCallTimeout`).
    static let explainFactsWait: Duration = .milliseconds(3_500)
    private let lateWait: Duration
    private let lateMaxAge: Duration

    public static let defaultRecallBudget: Duration = .seconds(1)
    public static let defaultRecallLateWindow: Duration = .seconds(4)
    public static let recallLookupLine = "Let me look that up."
    static let afterRecallBudget: Duration = .seconds(3)

    /// Said only when a search really runs and nothing of the reply was spoken yet.
    static func lookupLine(query: String, spokenSoFar: String, searches: Bool) -> String? {
        guard searches, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              spokenSoFar.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return recallLookupLine + " "
    }

    /// Promises nothing: the app speaks the truthful sentence when a dispatch really starts.
    public static let backgroundWorkNotice = "I’ll prepare a brief for you to review."
    /// Work whose result goes into the notepad says this instead.
    public static let notepadWorkNotice = "Sending an agent. Its suggestions will go in the notepad."
    public static let taskConfirmedNotice = "Okay, going ahead."
    static let videoTaskNotice = "I'll make that video in the background."
    /// Said before the island exists, so it claims only that one is coming.
    static let lateIslandLine = "The details are going on an island."
    static let lateDrawingLine = "I'm sketching it on the whiteboard."

    /// Only this copy drops repeat requests and noise turns; the last message is always kept.
    static func modelMessages(_ messages: [ConversationMessage], canvasRepeats: Set<String>,
                              noiseTurns: Set<String>, keepLastRepeat: Bool) -> [ConversationMessage] {
        guard let last = messages.indices.last else { return messages }
        let lastRepeat = messages.lastIndex {
            $0.role != .user && TurnHandoff.isRepeatRequest($0.text, canvasRepeats: canvasRepeats)
        }
        var dropped = Set<Int>()
        for (index, message) in messages.enumerated() where index != last {
            switch message.role {
            case .user:
                if noiseTurns.contains(message.text) { dropped.insert(index) }
            case .assistant, .context:
                guard TurnHandoff.isRepeatRequest(message.text, canvasRepeats: canvasRepeats) else { continue }
                if keepLastRepeat, index == lastRepeat { continue }
                dropped.insert(index)
                // The words it was about go too, unless a later reply answered them.
                let after = messages[(index + 1)...].first { $0.role != .context }
                guard after?.role == .user,
                      let before = messages[..<index].lastIndex(where: { $0.role != .context }),
                      messages[before].role == .user else { continue }
                dropped.insert(before)
            }
        }
        return messages.enumerated().compactMap { dropped.contains($0.offset) ? nil : $0.element }
    }

    /// Where the last two cut lines stopped, read from `heardWords`, so the voice knows its history holds only what was heard.
    static func cutReplyNote(_ messages: [ConversationMessage]) -> String? {
        let cut = messages.filter { $0.heardWords != nil }.suffix(2)
        guard !cut.isEmpty else { return nil }
        return cut.map { message in
            var heard = message.text
            if heard.hasPrefix(ConversationMessage.canvasLinePrefix) {
                heard = String(heard.dropFirst(ConversationMessage.canvasLinePrefix.count))
            }
            let tail = heard.split(whereSeparator: \.isWhitespace).suffix(12).joined(separator: " ")
            return "- Your earlier reply was cut off after \(message.heardWords ?? 0) words: the person heard it only up to "
                + "\"\(tail)\" and did not hear the rest."
        }.joined(separator: "\n")
    }


    /// English openers only; other languages keep the question whole, minus its question mark.
    static func guessedRequest(from question: String) -> String {
        var text = question.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, "?？".contains(last) { text.removeLast() }
        for opener in ["did you mean that", "did you mean", "do you mean that", "do you mean"]
        where text.lowercased().hasPrefix(opener) {
            text = String(text.dropFirst(opener.count))
            break
        }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: ":,—– ").union(.whitespacesAndNewlines))
    }

    public init(
        sender: any VoiceStreaming,
        credential: VoiceCredential,
        model: String = VoiceRequest.defaultModel,
        context: @escaping @Sendable () -> VoiceContext.Assembled,
        router: (any VoiceTurnRouting)? = nil,
        planner: @escaping @Sendable (Decide.DecideInput, Decide.BoardState, Decide.Thresholds,
                                      Decide.ChannelRegistry) -> Decide.TurnPlan,
        loopListDrawing: LoopListDrawer? = nil,
        retriever: (any BoardRetrieving)? = nil,
        recallBudget: Duration = ReplyProcessor.defaultRecallBudget,
        recallLateWindow: Duration = ReplyProcessor.defaultRecallLateWindow,
        holdsUnspokenTail: Bool = true,
        speechChunker: SpokenFilterConfig.Chunker = .bicycle,
        cueTable: (@Sendable (TurnAnchor?, Bool) -> CueTable?)? = nil,
        boardState: any BoardStateProvider = EmptyBoardStateProvider(),
        staging: any PlanStaging = NoPlanStaging(),
        channels: Decide.ChannelRegistry = .shipped,
        speaks: Bool = true,
        boardID: UUID? = nil,
        presenter: (@Sendable (PresentationRequest) async -> Void)? = nil,
        browserTabs: (any BrowserTabVoicing)? = nil,
        lateWait: Duration = ReplyProcessor.defaultLateWait,
        lateMaxAge: Duration = ReplyProcessor.defaultLateMaxAge,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }
    ) {
        self.browserTabs = browserTabs
        self.lateWait = lateWait
        self.lateMaxAge = lateMaxAge
        self.cueTable = cueTable
        self.sender = sender
        self.credential = credential
        self.model = model
        self.context = context
        self.router = router
        self.planner = planner
        self.loopListDrawing = loopListDrawing
        self.retriever = retriever
        self.boardStateProvider = boardState
        self.staging = staging
        self.channels = channels
        self.speaks = speaks
        self.boardID = boardID
        self.presenter = presenter
        self.recallBudget = recallBudget
        self.recallLateWindow = recallLateWindow
        self.holdsUnspokenTail = holdsUnspokenTail
        self.speechChunker = speechChunker
        self.trace = trace
    }

    public func interrupted() {
        interruptions += 1
        for waiting in pendingPictures.values {
            for piece in waiting.pieces { piece.visual?.fail("barge-in") }
        }
        pendingPictures.removeAll()
        if let op = exampleOp {
            ExampleWriterTasks.shared.cancel(op, reason: "barge-in")
            exampleOp = nil
        }
    }

    /// Starts the example writer beside the voice reply once the turn needs a worked example; whiteboard and island paths read the same task.
    private func startExampleEarly(_ turn: ShapedTurn, voiceSpeaksScene: Bool = false, turnAt: Date? = nil) {
        sceneFeed = nil
        guard let explanation = turn.explanation,
              let piece = turn.presentations.first(where: { piece in
                  piece.way.map { $0.needsExample(onIsland: piece.place == .island) } == true
              }), let way = piece.way else { return }
        if explanation.supports.contains(.code), piece.teachingExample?.record != nil {
            trace("example writer early start=skipped reason=code_uses_held_record op=\(turn.operationID)")
            return
        }
        var request = PresentationRequest(
            place: piece.place, question: piece.request ?? turn.question, spokenGist: "",
            operationID: turn.operationID, voiceContext: turn.voiceContext.turnContextBlocks,
            conversation: turn.conversation, placement: piece.placement, drawing: piece.drawing,
            presentation: piece.place == .island ? turn.presentation : nil)
        request.explanation = explanation
        request.teachingExample = piece.teachingExample
        request.redrawOf = piece.redrawOf
        request.explainPiece = way
        request.drawingIsAnswer = piece.drawingIsAnswer
        request.voiceSpeaksScene = voiceSpeaksScene
        // The writer call waits for the voice's opening; the voice itself is not held.
        let started: Bool
        if voiceSpeaksScene {
            let feed = ExampleSceneFeed()
            sceneFeed = feed
            let deadline = (turnAt ?? Date()).addingTimeInterval(Self.sceneWaitSeconds)
            started = ExampleWriterTasks.shared.start(request, from: "decision", waitingFor: feed, until: deadline)
        } else {
            started = ExampleWriterTasks.shared.start(request, from: "decision")
        }
        if started { exampleOp = turn.operationID }
        trace("example writer early start=\(started ? "yes" : "no writer") place=\(piece.place.rawValue)"
              + " voice_speaks_scene=\(voiceSpeaksScene ? "yes" : "no")"
              + " way=\(way.rawValue) op=\(turn.operationID)")
    }

    /// Settles the pending picture on the example's form; with no writer it goes on the whiteboard plan.
    private func watchPendingPicture(_ ctx: TurnContext, push: Push) {
        let operationID = ctx.operationID
        guard let task = ExampleWriterTasks.shared.existing(operationID) else {
            trace("picture settled op=\(operationID) by=no_example_task form=none place=whiteboard")
            shaped?.picturePending = false
            return
        }
        Task { [weak self] in
            let first = await ExampleWriterTasks.shared.firstOutcome(operationID)
            let outcome: ExampleOutcome
            if let first { outcome = first } else { outcome = await task.value }
            await self?.pictureSettled(outcome, ctx, push: push)
        }
    }

    /// Parties exchanging things go on the island; anything else on the whiteboard.
    private func pictureSettled(_ outcome: ExampleOutcome, _ ctx: TurnContext, push: Push) async {
        let operationID = ctx.operationID
        let streaming = shaped?.operationID == operationID && shaped?.picturePending == true
            && pendingPictures[operationID] == nil
        let waiting = pendingPictures[operationID]
        guard streaming || waiting != nil else {
            trace("picture settled op=\(operationID) form=\(outcome.traceName) place=none reason=turn_gone")
            return
        }
        let epoch = streaming ? (shaped?.epoch ?? 0) : (waiting?.turn.epoch ?? 0)
        guard epoch == interruptions, !Task.isCancelled else {
            pendingPictures[operationID] = nil
            trace("picture settled op=\(operationID) form=\(outcome.traceName) place=none reason=barge_in")
            return
        }
        let recordOwnedOpening = streaming ? shaped?.recordOwnedOpening == true
            : waiting?.turn.recordOwnedOpening == true
        if recordOwnedOpening {
            switch outcome {
            case .record: break
            case .notAProcess, .failed:
                pendingPictures[operationID] = nil
                if shaped?.operationID == operationID { shaped?.picturePending = false }
                let pieces = streaming ? (shaped?.presentations ?? []) : (waiting?.pieces ?? [])
                for piece in pieces { piece.visual?.fail("example unavailable") }
                if outcome != .failed("cancelled") {
                    let notice = ResponseReleaseGate(initiallyOpen: true)
                    await notice.notice("I couldn't prepare that example. Please try again.", push: push)
                    await push(LLMResponseEndFrame(stopReason: "error"))
                }
                trace("teaching opening failed form=\(outcome.traceName) op=\(operationID)")
                return
            }
        }
        let alternative = streaming ? shaped?.pictureAlternative : waiting?.turn.pictureAlternative
        let visual = streaming ? shaped?.presentations.compactMap(\.visual).first
            : waiting?.pieces.compactMap(\.visual).first
        let exchange = outcome.isExchange && alternative != nil
        trace("picture settled op=\(operationID) by=form form=\(outcome.traceName)"
              + " place=\(exchange ? "island" : "whiteboard") reply=\(streaming ? "streaming" : "ended")")
        guard exchange, var island = alternative else {
            pendingPictures[operationID] = nil
            if shaped?.operationID == operationID { shaped?.picturePending = false }
            if streaming {
                lockPictureOwner("whiteboard", operationID: operationID, decidedBy: "form")
                await presentIfReady(push: push)
            } else if let waiting {
                for piece in waiting.pieces {
                    await present(piece, of: waiting.turn, gist: waiting.gist, reply: waiting.reply, push: push)
                }
            }
            return
        }
        // Keep the picture pending across these awaits, or voice callbacks can launch the old whiteboard plan.
        if let last = lastVersion, last.turn == operationID { island.version = max(island.version, last.version + 1) }
        await record(island, ctx, push: push)
        guard epoch == interruptions, !Task.isCancelled else {
            pendingPictures[operationID] = nil
            trace("picture settlement dropped op=\(operationID) reason=barge_in_after_record")
            return
        }
        for line in island.planNotes { trace(line + " op=\(operationID)") }
        _ = await stage(island, turn: operationID)
        guard epoch == interruptions, !Task.isCancelled else {
            pendingPictures[operationID] = nil
            trace("picture settlement dropped op=\(operationID) reason=barge_in_after_stage")
            return
        }
        var islands = Self.presentations(of: island).filter { $0.place == .island }
        // Held targets and look offers already hold this promise; it must resolve to the island.
        if !islands.isEmpty { islands[0].visual = visual }
        // The reply may have ended during staging: re-read, do not reuse the pre-await flag.
        let parked = pendingPictures.removeValue(forKey: operationID)
        if parked == nil, shaped?.operationID == operationID, shaped?.picturePending == true {
            // One island, never two: the exchange island replaces the section island.
            shaped?.presentations.removeAll { !$0.presented && ($0.place != .island || $0.holdsSections) }
            shaped?.presentations += islands
            shaped?.explanation = island.explanation
            if let presentation = island.presentation { shaped?.presentation = presentation }
            shaped?.picturePending = false
            lockPictureOwner("island", operationID: operationID, decidedBy: "form")
            return
        }
        guard let parked else {
            trace("picture settlement dropped op=\(operationID) reason=turn_gone_after_stage")
            return
        }
        if shaped?.operationID == operationID { shaped?.picturePending = false }
        var turn = parked.turn
        turn.explanation = island.explanation
        if let presentation = island.presentation { turn.presentation = presentation }
        turn.picturePending = false
        for piece in islands {
            await present(piece, of: turn, gist: parked.gist, reply: parked.reply, push: push)
        }
    }

    /// Stops the example writer when no other piece of the turn still needs the example.
    private func cancelExampleIfWithdrawn(_ operationID: UUID, excluding replaced: Set<String> = []) {
        guard exampleOp == operationID else { return }
        let turn = shaped?.operationID == operationID ? shaped : pendingPictures[operationID]?.turn
        let needs = turn?.presentations.contains { piece in
            guard !replaced.contains(piece.id) else { return false }
            guard piece.way.map({ $0.needsExample(onIsland: piece.place == .island) }) == true else { return false }
            if let reserved = piece.reserved, turn?.withdrawnDraws.contains(reserved) == true { return false }
            return true
        } ?? false
        guard !needs else { return }
        ExampleWriterTasks.shared.cancel(operationID, reason: "withdrawn")
        exampleOp = nil
    }

    // MARK: - One turn

    public func run(_ turn: DecidedTurn, queries: DecideQueries, push: Push) async -> TurnFinished {
        TurnStages.stamp("decide→reply", turn.context.operationID)
        let call = turn.context.call
        turnResults[call] = TurnFinished()
        turnQueries[call] = queries
        if let recorded = turn.recorded { recordedPlans = recorded }
        if let last = turn.lastVersion { lastVersion = last }
        factsWaits[call] = turn.facts
        await perform(turn.plan, late: turn.late, turn.context, push: push)
        if let line = TurnStages.take(turn.context.operationID) { trace(line) }
        factsWaits[call] = nil
        turnQueries[call] = nil
        return turnResults.removeValue(forKey: call) ?? TurnFinished()
    }

    public func respondToEvent(_ event: EventVoiceFrame, queries: DecideQueries, push: Push) async -> TurnFinished {
        let call = UUID()
        turnResults[call] = TurnFinished()
        turnQueries[call] = queries
        await answerEvent(event, call: call, push: push)
        turnQueries[call] = nil
        return turnResults.removeValue(forKey: call) ?? TurnFinished()
    }

    private func note(_ change: HeldOfferChange?, call: UUID) {
        if let change { turnResults[call]?.offer = change }
    }

    /// Hands back what the call did so far, before the reply's end frame.
    private func handBack(_ call: UUID) async {
        guard let queries = turnQueries[call], let done = turnResults[call] else { return }
        turnResults[call] = TurnFinished()
        await queries.finish(done)
    }

    private func answerEvent(_ event: EventVoiceFrame, call: UUID, push: Push) async {
        let plan = event.plan
        guard Self.isEventVoice(plan) else { return }
        let operationID = event.operationID ?? UUID()
        let push = push.stampingReplyStarts(turn: operationID, replies: spokenReplies)
        trace("event voice " + plan.traceLine + " op=\(operationID)")
        let ran = await stage(plan, turn: operationID)
        let board = await boardStateProvider.boardState()
        let prompt = Self.eventVoicePrompt(plan, ran: ran, board: board)
        let messages = Self.eventMessages(event)
        let voiceContext = context()
        let urlRequest: HTTPRequest
        do {
            urlRequest = try VoiceRequest.build(credential: credential, context: Self.adding(prompt, to: voiceContext),
                                                messages: messages, model: model, streaming: true, tools: [])
        } catch {
            trace("event voice op=\(operationID) not built: \(error.localizedDescription)")
            return
        }
        shaped = ShapedTurn(presentations: [], question: plan.eventContext ?? "", operationID: operationID,
                            conversation: messages, voiceContext: voiceContext, cues: nil,
                            speech: ShapedSpeech(planSentences: Self.planSentences(prompt),
                                                 limit: .limit(for: speaks ? plan.voiceBudget : .full)),
                            reads: !speaks)
        defer { if shaped?.operationID == operationID { shaped = nil } }
        // Held until its text is in, then checked against `stillCurrent` before any of it is spoken.
        let gate = ResponseReleaseGate(initiallyOpen: event.stillCurrent == nil)
        await gate.begin(push: push)
        let result: StreamResult
        switch await consume(urlRequest, push: push, speaking: true, responseGate: gate,
                             operationID: operationID, pass: "event") {
        case .cancelled:
            return
        case let .failed(reason):
            trace("event voice op=\(operationID) failed: \(reason)")
            TraceEvents.decision("turn_error", ["stage": .string("voice_reply"), "reason": .string("stream_failed")])
            await push(LLMResponseEndFrame(stopReason: "error"))
            return
        case let .done(done):
            result = done
        }
        let tail = shaped?.speech.finish() ?? ""
        if !tail.isEmpty {
            await gate.text(tail, push: push)
            await gate.textBlockEnded(push: push)
        }
        if let stillCurrent = event.stillCurrent {
            let current = await stillCurrent()
            await gate.resolve(shouldRespond: current, push: push)
            guard current else {
                trace("event voice op=\(operationID) dropped unheard: the state it was written for changed")
                await handBack(call)
                await push(LLMResponseEndFrame(stopReason: "dropped"))
                return
            }
        }
        let said = shaped.map { $0.replyGuard.cut.isEmpty ? $0.stream.spoken : $0.guardedText } ?? result.text
        // The plan says the line asks; its words are what the person heard.
        if let offer = plan.offer, let line = lastSentence(said) {
            var asked = offer
            asked.asked = line
            note(.hold(HeldOffer(offer: asked, turn: operationID,
                                 heldAt: Date(), playback: speaks ? .pending : .played,
                                 span: offerSpan(line, turn: operationID), epoch: interruptions)), call: call)
            trace("offer held kind=\(offer.kind.traceName) op=\(operationID)")
        }
        await handBack(call)
        await push(LLMResponseEndFrame(stopReason: result.stopReason))
    }

    private func perform(_ plan: Decide.TurnPlan, late: Task<Decide.TurnPlan, Never>?, _ ctx: TurnContext,
                         push: Push) async {
        guard await waitForRest(plan, ctx) else { return }
        var plan = plan
        var late = late
        // Explain facts already in before the voice starts plan the explanation at once.
        if !plan.holdsForFinal, plan.intent == .answer, let facts = factsWaits[ctx.call],
           let outcome = await facts.landed() {
            factsWaits[ctx.call] = nil
            if let explained = outcome.plan, Self.islandKeepsPicture(start: plan, explained: explained) {
                trace("explain facts: island answer keeps its picture on the island op=\(ctx.operationID)")
                trace(outcome.traceLine(operationID: ctx.operationID, applied: "none"))
            } else if var explained = outcome.plan {
                let had = Set(plan.pieces.map(\.id))
                explainAdded = (ctx.operationID, Set(explained.pieces.filter { piece in
                    guard !had.contains(piece.id), case .whiteboard = piece.content else { return false }
                    return true
                }.map(\.id)))
                explained.version = max(explained.version, plan.version)
                plan = explained
                late?.cancel()
                late = nil
                trace(outcome.traceLine(operationID: ctx.operationID, applied: "before_voice"))
            } else {
                trace(outcome.traceLine(operationID: ctx.operationID, applied: "none"))
            }
        }
        await record(plan, ctx, push: push)
        if let line = plan.briefDecision { trace(line + " op=\(ctx.operationID)") }
        if let line = plan.lookDecision { trace(line + " op=\(ctx.operationID)") }
        for line in plan.planNotes { trace(line + " op=\(ctx.operationID)") }
        if let line = plan.coverageDecision { trace("[canvas] coverage gate op=\(ctx.operationID) " + line) }
        if let line = plan.twoWayDecision { trace("two-way decided op=\(ctx.operationID) " + line) }
        if let line = plan.explainDecision { trace(line + " op=\(ctx.operationID)") }
        for line in plan.combinedDecisions { trace(line + " op=\(ctx.operationID)") }
        let ran = await stage(plan, turn: ctx.operationID)
        await reportActed(ran, push: push)
        if !Self.needsStaging(plan) { await staging.replied(plan, turn: ctx.operationID) }
        TurnStages.stamp("reply_stage", ctx.operationID)
        if plan.holdsForFinal, let late {
            await holdForFinal(plan, ran: ran, late: late, ctx, push: push)
            return
        }
        if case .noise = plan.intent {
            // Words kept as context during a drawing stay in what the voice sees; only the reply is skipped.
            if case .keptAsContext = plan.drawingSpeech {
                trace("drawing period: speech kept as context, no reply op=\(ctx.operationID)")
            } else if let words = ctx.request.messages.last(where: { $0.role == .user })?.text {
                noiseTurns.insert(words)
            }
            // A real ASR turn still owes the pipeline one terminal outcome.
            await push(OutcomeFrame(outcome: .abandoned(.judgedNotARequest)))
            await push(StateFrame(state: .listening))
            note(settleOffer(after: plan, turn: ctx.operationID, playback: offerPlayback(ctx.turn)), call: ctx.call)
            return
        }
        if callsVoiceModel(plan, ran: ran) {
            // A differing final plan that lands before first audio replaces the pause plan whole.
            if var whole = await respond(plan, ran: ran, late: late, ctx, push: push) {
                whole.version = max(whole.version, plan.version + 1)
                var replaced = ctx
                replaced.lateKeepsPause = false
                replaced.lateWhole = nil
                await perform(whole, late: nil, replaced, push: push)
            }
            return
        }
        let gate = ResponseReleaseGate(initiallyOpen: true)
        await gate.begin(push: push)
        var said = ""
        for text in Self.fixedLines(plan, ran: ran) {
            await gate.line(text, push: push)
            said += text
        }
        if let notice = await runWorkActions(plan.actions, plan: plan, ctx, gate: gate, push: push,
                                             announces: plan.voiceBudget != .answerAndCheck) {
            said += notice
        }
        var inForce = plan
        var pending: Task<Decide.TurnPlan, Never>?
        var endOwed = true
        if let late {
            switch await Deadline.race(lateWait, { await late.value }) {
            case let .value(final):
                let currentTurnID = await turnQueries[ctx.call]?.currentTurnID()
                guard !Task.isCancelled, currentTurnID == ctx.operationID else { return }
                await traceLatePath(ctx, "merged after audio")
                let revision = Decide.revise(pause: plan, final: final, pauseRan: true)
                if said.isEmpty || revision.isNone {
                    inForce = await apply(revision, to: plan, ctx, gate: gate, push: push)
                } else {
                    // One fixed line per reply: the revision's line is its own reply, not appended to the line already said.
                    await push(LLMResponseEndFrame(stopReason: nil))
                    let own = ResponseReleaseGate(initiallyOpen: true)
                    inForce = await apply(revision, to: plan, ctx, gate: own, push: push)
                    endOwed = await own.hasBegun
                }
            case .failed, .timedOut:
                trace("final plan not back within \(lateWait); the reply ends on the plan in force "
                      + "op=\(ctx.operationID)")
                pending = late
            }
        }
        note(settleOffer(after: inForce, turn: ctx.operationID, playback: offerPlayback(ctx.turn)), call: ctx.call)
        endTurn(ctx, said: said)
        await handBack(ctx.call)
        if endOwed { await push(LLMResponseEndFrame(stopReason: nil)) }
        if let pending, !Task.isCancelled { awaitLateRevision(pending, current: inForce, ctx, push: push) }
    }

    /// A holding line while Jev's coverage answers are out; the final plan then runs whole.
    private func holdForFinal(_ plan: Decide.TurnPlan, ran: [Decide.Action], late: Task<Decide.TurnPlan, Never>,
                              _ ctx: TurnContext, push: Push) async {
        let epoch = interruptions
        let gate = ResponseReleaseGate(initiallyOpen: true)
        await gate.begin(push: push)
        for text in Self.fixedLines(plan, ran: ran) { await gate.line(text, push: push) }
        await push(LLMResponseEndFrame(stopReason: nil))
        var next: Decide.TurnPlan
        switch await Deadline.race(lateMaxAge, { await late.value }) {
        case let .value(final):
            next = final
        case .failed, .timedOut:
            trace("final plan not back within \(lateMaxAge) after the holding line; the voice answers on the "
                  + "holding plan op=\(ctx.operationID)")
            next = plan
            next.pieces = [Decide.Piece(id: "voice", channel: plan.pieces.first?.channel ?? "voice", content: .voice)]
            next.voiceBudget = .full
            next.holdsForFinal = false
        }
        let currentTurnID = await turnQueries[ctx.call]?.currentTurnID()
        guard !Task.isCancelled, interruptions == epoch, currentTurnID == ctx.operationID else {
            trace("held turn dropped: a barge-in or a new turn came during the wait op=\(ctx.operationID)")
            return
        }
        next.holdsForFinal = false
        next.afterHoldingLine = true
        next.version = max(next.version, plan.version + 1)
        await perform(next, late: nil, ctx, push: push)
    }

    /// When the reply ends on an unplanned question, the revision's islands and drawings drop: the person is answering it.
    private func afterQuestionBack(_ revision: Decide.Revision, reply: String, current: Decide.TurnPlan,
                                   _ ctx: TurnContext) -> Decide.Revision {
        guard Self.asksBack(reply, plan: current) else { return revision }
        var kept = revision
        func isVisual(_ piece: Decide.Piece) -> Bool {
            switch piece.content {
            case .island, .whiteboard: true
            default: false
            }
        }
        func isVisual(_ action: Decide.Action) -> Bool {
            switch action {
            case .openIsland, .draw, .amend: true
            default: false
            }
        }
        let droppedPieces = kept.added.filter(isVisual).map(\.id)
        kept.added.removeAll(where: isVisual)
        kept.actions.removeAll(where: isVisual)
        kept.plan.pieces.removeAll { droppedPieces.contains($0.id) }
        kept.plan.actions.removeAll(where: isVisual)
        kept.followUp = nil
        trace("plan revision after a question back: dropped=\(droppedPieces) follow_up=none op=\(ctx.operationID)")
        return kept
    }

    static func asksBack(_ reply: String, plan: Decide.TurnPlan) -> Bool {
        let text = CueMarkers.strip(reply).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = text.last, last == "?" || last == "？" else { return false }
        let planned = plan.offer != nil || plan.pieces.contains { piece in
            switch piece.content {
            case .island, .whiteboard: true
            default: false
            }
        }
        return !planned
    }

    /// A final plan that lands after its reply ended runs as its own revision and reply, if its turn is still current.
    private func awaitLateRevision(_ late: Task<Decide.TurnPlan, Never>, current: Decide.TurnPlan,
                                   _ ctx: TurnContext, push: Push) {
        let endedAt = Date()
        let interruptionsAtEnd = interruptions
        turnResults[ctx.call]?.lateRevision = LateRevisionWait(late: late, current: current, context: ctx, push: push,
                                                   endedAt: endedAt, interruptionsAtEnd: interruptionsAtEnd)
    }

    private func lateMayAct(_ ctx: TurnContext, endedAt: Date, interruptionsAtEnd: Int,
                            activity: DecideActivity) -> String? {
        if Task.isCancelled { return "cancelled" }
        if activity.currentTurnID != ctx.operationID || shaped != nil { return "its turn is over" }
        if interruptions != interruptionsAtEnd { return "a barge-in came after the reply" }
        // Still playing: only a barge-in ends it.
        if activity.speaking { return nil }
        // Playback end when the speaker reported one, else text end (a lane with no audio).
        let end = max(endedAt, activity.lastPlaybackEnd)
        if activity.lastActivity > end { return "the person spoke after the reply" }
        let age = Date().timeIntervalSince(end)
        let cap = Double(lateMaxAge.components.seconds) + Double(lateMaxAge.components.attoseconds) / 1e18
        if age > cap { return String(format: "%.1fs after the reply, past its cap", age) }
        return nil
    }

    public func lateRevision(_ final: Decide.TurnPlan, _ wait: LateRevisionWait,
                      activity: DecideActivity) async -> TurnFinished {
        var done = TurnFinished()
        let current = wait.current, ctx = wait.context, push = wait.push
        let endedAt = wait.endedAt, interruptionsAtEnd = wait.interruptionsAtEnd
        if let reason = lateMayAct(ctx, endedAt: endedAt, interruptionsAtEnd: interruptionsAtEnd,
                                   activity: activity) {
            trace("late final plan dropped: \(reason) op=\(ctx.operationID)")
            return done
        }
        await traceLatePath(ctx, "merged after audio")
        let shown = Set(current.pieces.filter { !$0.isSpoken }.map(\.id))
        let (revision, replaced) = Self.finalRevision(current: current, final: final, shown: shown, announced: shown)
        withdrawStarted(replaced, ctx)
        guard !revision.isNone else {
            trace("plan revision: none op=\(ctx.operationID)")
            return done
        }
        let gate = ResponseReleaseGate(initiallyOpen: true)
        lastAppliedLine = nil
        // A late final plan is appended whole; the question-back rule does not apply.
        let inForce = await apply(revision, to: current, ctx, gate: gate, push: push)
        if await gate.hasBegun { await push(LLMResponseEndFrame(stopReason: nil)) }
        // A barge-in refused what the revision pushed, so the offer it answered is not settled.
        guard interruptions == interruptionsAtEnd, !Task.isCancelled else {
            trace("late revision cut by a barge-in; held offer kept op=\(ctx.operationID)")
            return done
        }
        done.offer = settleOffer(after: inForce, turn: ctx.operationID, playback: offerPlayback(ctx.turn))
        if let line = lastAppliedLine {
            done.lateLine = line
        }
        return done
    }

    /// The new island goes, even when announced or already handed to its author.
    static func withdrawsStartedIsland(current: Decide.TurnPlan, final: Decide.TurnPlan) -> Bool {
        guard current.answerPlace == .newIsland, case .existing = final.answerPlace else { return false }
        return true
    }

    static func finalRevision(current: Decide.TurnPlan, final: Decide.TurnPlan, shown: Set<String>,
                              announced: Set<String>) -> (Decide.Revision, replaced: [String]) {
        guard withdrawsStartedIsland(current: current, final: final) else {
            let revision = Decide.revise(pause: current, final: final, shown: shown, pauseRan: true)
            return (keepingAnnounced(revision, announced: announced, current: current), [])
        }
        let replaced = current.pieces.filter { piece in
            if case .island = piece.content { piece.reserved != nil } else { false }
        }.map(\.id)
        let revision = Decide.revise(pause: current, final: final, shown: shown.subtracting(replaced), pauseRan: true)
        return (revision, replaced)
    }

    private func withdrawStarted(_ replaced: [String], _ ctx: TurnContext) {
        guard !replaced.isEmpty else { return }
        cancelExampleIfWithdrawn(ctx.operationID, excluding: Set(replaced))
        for id in replaced {
            guard startedIslands?.turn == ctx.operationID, let visual = startedIslands?.visuals[id] else {
                trace("placement: new island \(id) withdrawn before its author started op=\(ctx.operationID)")
                continue
            }
            startedIslands?.visuals[id] = nil
            visual.withdraw()
            trace("placement: new island \(id) withdrawn; its author stops op=\(ctx.operationID)")
        }
    }

    /// The board never gets both the announced island and a new one.
    static func keepingAnnounced(_ revision: Decide.Revision, announced: Set<String>,
                                 current: Decide.TurnPlan) -> Decide.Revision {
        func isIsland(_ piece: Decide.Piece) -> Bool { if case .island = piece.content { true } else { false } }
        guard current.pieces.contains(where: { announced.contains($0.id) && isIsland($0) }) else { return revision }
        let newIslands = revision.added.filter(isIsland)
        guard !newIslands.isEmpty else { return revision }
        func belongs(_ action: Decide.Action) -> Bool {
            newIslands.contains { piece in
                switch action {
                case let .openIsland(address): piece.reserved == address
                case let .amend(address): piece.target == address
                default: false
                }
            }
        }
        var out = revision
        out.added.removeAll(where: isIsland)
        out.actions.removeAll(where: belongs)
        out.plan.pieces.removeAll { piece in newIslands.contains { $0.id == piece.id } }
        out.plan.actions.removeAll(where: belongs)
        out.plan.placement = current.placement
        if out.followUp?.line == nil, out.added.isEmpty { out.followUp = nil }
        return out
    }

    private func callsVoiceModel(_ plan: Decide.TurnPlan, ran: [Decide.Action]) -> Bool {
        if Self.handsOffWithVoice(plan) { return true }
        if case .work = plan.intent { return false }
        if case .showBrief = plan.intent, ran.isEmpty { return false }
        return plan.voiceBudget != .none && plan.pieces.contains { $0.content == .voice }
    }

    private func record(_ plan: Decide.TurnPlan, _ ctx: TurnContext, push: Push, held: Bool = false) async {
        if recordedPlans?.turn != ctx.operationID { recordedPlans = (ctx.operationID, []) }
        guard recordedPlans?.versions.insert(plan.version).inserted == true else { return }
        if lastVersion?.turn != ctx.operationID || plan.version > (lastVersion?.version ?? 0) {
            lastVersion = (ctx.operationID, plan.version)
        }
        trace(plan.traceLine + (held ? " held" : "") + " op=\(ctx.operationID)")
        ctx.record(plan)
        // The route applies before the frame goes out, so reserved islands land in the task's area.
        if !held, let route = plan.boardTask {
            if let line = plan.taskRouteLine { trace(line + " op=\(ctx.operationID)") }
            let words = plan.taskInstruction
                ?? [ctx.board.mergedRequest, ctx.turn.text].compactMap { $0 }.joined(separator: " ")
            await staging.applyTaskRoute(route, instruction: words, islandIDs: plan.mintedIslands,
                                         turn: ctx.operationID)
        }
        await push(TurnPlanFrame(plan: plan, turnID: ctx.operationID, held: held))
        if !held, let look = plan.showTaskArea, let taskID = look.taskID {
            if let line = plan.taskRouteLine { trace(line + " op=\(ctx.operationID)") }
            await staging.showTaskArea(taskID)
        }
    }

    /// The turn's task and the full open-task list Jev's `which_task` reads, never clipped.
    static func taskContext(_ plan: Decide.TurnPlan, board: Decide.BoardState) -> String? {
        var lines: [String] = []
        if let look = plan.showTaskArea, let label = look.label {
            lines.append("Bicycle is moving the view to the area of the task \(label) now.")
        }
        if let route = plan.boardTask, let id = route.taskID, let label = route.label {
            let known = board.boardTasks.first { $0.id == id }
            let recent = Array((known?.instructions ?? []).suffix(3))
            let quoted = recent.map { "\"" + $0.split(whereSeparator: \.isNewline).joined(separator: " ") + "\"" }
            lines.append("Current task: \(label)." + (quoted.isEmpty ? ""
                : " Recent instructions in this task: " + quoted.joined(separator: "; ") + "."))
        }
        if !board.boardTasks.isEmpty {
            lines.append("The person's open tasks on this board:")
            lines += board.boardTasks.map { "- " + $0.summary }
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    /// The voice never claims a change staging did not start.
    static func fixedLines(_ plan: Decide.TurnPlan, ran: [Decide.Action]) -> [String] {
        let lines = plan.pieces.compactMap { piece -> String? in
            if case let .line(text) = piece.content { return text }
            return nil
        }
        if case .workflow = plan.intent {
            return ran.compactMap { action -> String? in
                if case let .say(text) = action { return text }
                return nil
            }
        }
        if case .showBrief = plan.intent, lines.isEmpty {
            let said = ran.compactMap { action -> String? in
                if case let .say(text) = action { return text }
                return nil
            }
            if !said.isEmpty { return said }
            if !ran.isEmpty { return [Decide.Line.briefShown] }
        }
        if case .serve = plan.intent {
            let said = ran.compactMap { action -> String? in
                if case let .say(text) = action { return text }
                return nil
            }
            if !said.isEmpty { return said }
        }
        guard ran.isEmpty else { return lines }
        switch plan.intent {
        case .edit where !lines.isEmpty: return [Decide.Line.editNotStarted]
        case .undo where !lines.isEmpty: return [Decide.Line.nothingUndone]
        case .splitBrief where !lines.isEmpty: return [Decide.Line.editNotStarted]
        case .showBrief: return [Decide.Line.briefNotFound]
        default: return lines
        }
    }

    private func stage(_ plan: Decide.TurnPlan, turn: UUID) async -> [Decide.Action] {
        guard Self.needsStaging(plan) else { return [] }
        let ran = await staging.stage(plan, turn: turn)
        trace("plan staged version=\(plan.version) ran=\(ran.isEmpty ? "none" : ran.map(\.traceName).joined(separator: ","))")
        return ran
    }

    /// A staged change is the turn's outcome, spoken or not.
    private func reportActed(_ ran: [Decide.Action], push: Push) async {
        let acted = ran.filter { if case .say = $0 { false } else { true } }
        guard !acted.isEmpty else { return }
        await push(TurnActedFrame(action: acted.map(\.traceName).joined(separator: ",")))
    }

    static func needsStaging(_ plan: Decide.TurnPlan) -> Bool {
        if plan.walk != nil { return true }
        if plan.skillSection?.walksLoop == true { return true }
        if plan.videoOfIsland != nil || plan.skillSection != nil { return true }
        if plan.agentRun != nil { return true }
        if plan.brainstorm != nil { return true }
        if plan.decision != nil { return true }
        if plan.mockupRender != nil { return true }
        if plan.drawingSpeech != nil { return true }
        switch plan.intent {
        case .control, .edit, .undo, .endFocus, .createDocument, .focusDocument, .sendDocument, .showBrief,
             .splitBrief, .present, .restorePresentation, .workflow, .serve: return true
        default: break
        }
        return plan.actions.contains {
            switch $0 {
            case .show, .move, .stopSpeaking: true
            // Guide answers and change maps run only in staging; their intents are not matched above.
            case .guide, .changeMap, .answerAgent: true
            default: false
            }
        }
    }

    /// Found in whichever reply said it, so a later reply does not move it; a verbatim line is found as written or not at all.
    private func offerSpan(_ line: String, turn: UUID, modelPhrased: Bool = true) -> OfferSpan? {
        let replies = spokenReplies.replies(turn: turn).map { (reply: $0.reply, text: CueMarkers.strip($0.text)) }
        return OfferSpan.locate(line: CueMarkers.strip(line), in: replies, modelPhrased: modelPhrased)
    }

    /// Shown is heard: a reply the person reads needs no playback record.
    private func offerPlayback(_ turn: Decide.Turn) -> OfferPlayback { reads(turn) ? .played : .pending }

    /// The person reads this turn's reply: typed words, or a press on a board with no voice.
    private func reads(_ turn: Decide.Turn) -> Bool { turn.source.readsReply(voiceLive: speaks) }

    private func settleOffer(after plan: Decide.TurnPlan, turn: UUID, playback: OfferPlayback) -> HeldOfferChange? {
        if let offer = plan.offer {
            // The author mints its own island id; the offer learns it from the visual once shown.
            var visual: PendingVisual?
            if let current = shaped, current.operationID == turn {
                switch offer.kind {
                case let .walkFlowchart(root):
                    let id = plan.pieces.first(where: { $0.reserved == root })?.id
                    visual = current.presentations.first { $0.id == id }?.visual
                case .waysDeeper, .look:
                    visual = current.presentations.first?.visual
                default:
                    break
                }
            }
            let canvasSays = plan.pieces.contains { piece in
                if case let .line(text) = piece.content, !Decide.normalised(offer.asked).isEmpty {
                    return Decide.normalised(text).hasSuffix(Decide.normalised(offer.asked))
                }
                return false
            }
            let held = HeldOffer(offer: offer, turn: turn, heldAt: Date(), playback: playback,
                                 span: offerSpan(offer.asked, turn: turn, modelPhrased: !canvasSays),
                                 visual: visual, epoch: interruptions)
            trace("offer held kind=\(offer.kind.traceName) op=\(turn)")
            if case let .continueWalk(root, step) = offer.kind {
                trace("walk continue offer held surface=\(root.surface) step=\(step.map(String.init) ?? "none")"
                      + " by=reply op=\(turn)")
            }
            return .hold(held)
        }
        return nil
    }

    /// What this turn's reply spoke, after the guard's cut.
    private func spokenText(turn: UUID) -> String? {
        guard let current = shaped, current.operationID == turn else { return nil }
        return current.replyGuard.cut.isEmpty ? current.stream.spoken : current.guardedText
    }

    private func lastSentence(_ said: String) -> String? {
        let last = SpokenShape.sentences(in: CueMarkers.strip(said)).last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return last.isEmpty ? nil : last
    }

    private func holdGuess(after plan: Decide.TurnPlan, turn: UUID, heard: String, call: UUID,
                           playback: OfferPlayback) -> HeldOfferChange? {
        guard plan.voiceBudget == .guessMeaning, let said = spokenText(turn: turn) else { return nil }
        let reply = CueMarkers.strip(said).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !reply.isEmpty else { return nil }
        canvasRepeats.insert(Decide.normalised(reply))
        turnResults[call]?.canvasRepeats.insert(Decide.normalised(reply))
        let question = SpokenShape.sentences(in: reply).last ?? reply
        let held = HeldOffer(offer: Decide.Offer(asked: question, kind: .meaning(heard: heard, guess: Self.guessedRequest(from: question))),
                             turn: turn,
                             heldAt: Date(), playback: playback,
                             span: offerSpan(question, turn: turn), epoch: interruptions)
        trace("offer held kind=meaning op=\(turn)")
        return .hold(held)
    }

    private func endTurn(_ ctx: TurnContext, said: String) {
        turnResults[ctx.call]?.end = TurnEnd(utterance: ctx.utterance, said: said, speculativeOn: ctx.speculativeOn)
    }

    // MARK: - Work actions

    /// Before the run starts, so the run is born filling the turn's island and opens no progress window of its own.
    private func openTwoWayPlan(_ plan: Decide.TurnPlan, _ ctx: TurnContext) {
        guard let subject = plan.presentation?.twoWay, let boardID else { return }
        let amends = plan.pieces.contains { $0.target?.surface == subject }
        let opened = FollowUpDriver.openTwoWayPlan(subject: subject, boardID: boardID, question: ctx.turn.text,
                                                   gist: "", amends: amends, presentation: plan.presentation)
        trace("two-way plan opened before the run subject=\(subject) op=\(ctx.operationID)"
              + " mode=\(opened.map { $0.plan.mode.rawValue } ?? "none")")
    }

    @discardableResult
    private func runWorkActions(_ actions: [Decide.Action], plan: Decide.TurnPlan, _ ctx: TurnContext,
                                gate: ResponseReleaseGate, push: Push, announces: Bool = true) async -> String? {
        var calls: [ToolCallFrame] = []
        var notice: String?
        let request = ctx.request
        let utterance = ctx.utterance
        let segment = ctx.turn.text
        let offerAccepted = plan.intent == .offerReply(.accept)
        var sendsDispatch = false
        var handOffOnStart = false
        var handOffBriefs: [String] = []
        for action in actions {
            switch action {
            case let .dispatch(ref):
                sendsDispatch = true
                openTwoWayPlan(plan, ctx)
                let (said, fields) = Decide.Words.dispatchBrief(for: utterance)
                // "That race" means nothing to an agent without the passage it points at.
                let brief = AnchoredBrief.brief(question: said, about: ctx.anchorText)
                let held = ref.earlier ?? (ref.brief != nil ? ctx.board.pendingOffer?.brief : nil)
                // Decide's `.dispatch` opens a task; a refine of running work is its `.send`.
                let proposal: TaskProposal = offerAccepted ? .openFromOffer : .open
                let sent = ref.brief ?? brief
                var input = TaskEvent.dispatchInput(
                    brief: sent, understood: Self.backgroundWorkNotice, utterance: utterance,
                    heldRequest: held, proposal: proposal,
                    heldRouteFields: held.map(Decide.Words.backgroundRouteFields(in:)) ?? [:],
                    routeFields: fields)
                let review = briefSignals(ref, ctx)
                // A host without folders has no brief review; the request goes out at once.
                let decision: BriefReviewPolicy.Decision = ctx.board.capabilities.hasFolders
                    ? ctx.thresholds.briefReview.decide(review) : .send
                trace(BriefReviewPolicy.traceLine(outcome: decision.outcome, review) + " by=reply_processor"
                      + " folders=\(ctx.board.capabilities.hasFolders) detailedCut=\(ctx.thresholds.briefReview.detailedCut)"
                      + " op=\(ctx.operationID)")
                input.merge(review.inputFields) { _, signal in signal }
                if ref.usesNotepad { input[VoiceTool.briefUsesNotepadKey] = "true" }
                if ref.notepadOutput { input[VoiceTool.notepadOutputKey] = "true" }
                trace("dispatch: plan action \(action.traceName) op=\(ctx.operationID)")
                calls.append(ToolCallFrame(name: VoiceTool.sendToSession.name, input: input,
                                           userUtterance: request.userUtterance, operationID: request.operationID,
                                           presentation: plan.presentation))
                // The run takes the turn's id as its task id (`PendingDispatchBrief.job`).
                if proposal == .open || offerAccepted { TurnRecords.opened(task: request.operationID, op: ctx.operationID) }
                // The app answers confirmations and refinements; an accepted offer already said its line.
                if proposal == .open, !offerAccepted, !ref.unclear {
                    let opensBrief = decision.opens
                    notice = TaskEvent.isVideoRequest(utterance) ? Self.videoTaskNotice
                        : opensBrief ? Self.backgroundWorkNotice
                        : ref.notepadOutput ? Self.notepadWorkNotice : nil
                    // No filler: the voice says the hand-off once the lookup starts.
                    if notice == nil {
                        handOffOnStart = true
                        handOffBriefs.append(ref.brief ?? utterance)
                    }
                }
            case let .send(ref):
                trace("task event: plan action \(action.traceName) op=\(ctx.operationID)")
                switch ref.action {
                case .confirm:
                    calls.append(ToolCallFrame(
                        name: VoiceTool.sendToSession.name,
                        input: TaskEvent.dispatchInput(brief: segment, understood: "", utterance: segment,
                                                       proposal: .confirm),
                        userUtterance: request.userUtterance, operationID: request.operationID))
                case .refine, .new:
                    // A refine Canvas asked about carries the words it asked about, not the "yes".
                    let words = ref.brief ?? utterance
                    let (brief, fields) = Decide.Words.dispatchBrief(for: words, countsIterations: false)
                    // The task it joins is the turn record's (`TurnRecord.Run.taskID`).
                    let input = TaskEvent.dispatchInput(brief: brief, understood: Self.backgroundWorkNotice,
                                                        utterance: words, proposal: .refine, routeFields: fields)
                    calls.append(ToolCallFrame(
                        name: VoiceTool.sendToSession.name, input: input,
                        userUtterance: request.userUtterance, operationID: request.operationID))
                case .reroute:
                    // The task and its route are the turn record's (`TurnRecord.Run`).
                    calls.append(ToolCallFrame(name: VoiceTool.rerouteBackgroundTask.name, input: [:],
                                               userUtterance: segment, operationID: request.operationID))
                case .cancel, .stop:
                    // The app speaks the receipt, so nothing is said here.
                    let task = ctx.board.openTasks.first { $0.id == ref.task }
                    let target = task != nil && !Decide.Words.isGenericStop(segment) ? task?.brief ?? "" : ""
                    calls.append(ToolCallFrame(name: VoiceTool.cancelBackgroundTask.name, input: ["task": target],
                                               userUtterance: request.userUtterance,
                                               operationID: request.operationID))
                }
            case let .reroute(ref):
                // The task and its route are the turn record's (`TurnRecord.Run`).
                trace("steering: plan action \(action.traceName) op=\(ctx.operationID) segment=\(segment)"
                      + " route=\(ref.route.map { "\($0.harness?.rawValue ?? "-")/\($0.model ?? "-")/\($0.effort?.rawValue ?? "-")" } ?? "none")")
                calls.append(ToolCallFrame(name: VoiceTool.rerouteBackgroundTask.name, input: [:],
                                           userUtterance: segment, operationID: request.operationID))
            case let .openBrowserTab(site):
                trace("browser tab: plan action \(action.traceName) op=\(ctx.operationID)")
                calls.append(ToolCallFrame(name: VoiceTool.openBrowserTab.name,
                                           input: [VoiceTool.browserURLKey: site],
                                           userUtterance: request.userUtterance, operationID: request.operationID))
            case .show, .present, .restorePresentation, .serve, .move, .draw, .openIsland, .amend, .stopSpeaking,
                 .say, .changeMap, .guide, .answerAgent:
                continue
            }
        }
        if !announces { notice = nil }
        if notice != nil, ChatReplayBoards.shared.isReplaying(boardID) {
            trace("dispatch: no work notice on a chat replay board")
            notice = nil
        }
        if let notice { await gate.line(notice, push: push) }
        // Records the neutral hand-off line; it also keeps the late-island line off a dispatch turn.
        var recorded: String?
        if handOffOnStart, announces, !ChatReplayBoards.shared.isReplaying(boardID) {
            HandOffLine.voiceSaysOnStart(request.operationID)
            recorded = HandOffLine.neutralLine(briefs: handOffBriefs)
            trace("hand-off owner op=\(request.operationID) owner=voice when=lookup_started"
                  + " dispatches=\(handOffBriefs.count)")
        }
        for call in calls { await push(call) }
        // Marked sent where its brief goes out, not when the turn is staged.
        if sendsDispatch, plan.agentRun?.isDispatched == true {
            await staging.applyAgentRun(plan, turn: ctx.operationID)
        }
        return notice ?? recorded
    }

    private func briefSignals(_ ref: Decide.TaskRef, _ ctx: TurnContext) -> BriefReviewSignals {
        let held = ref.brief != nil ? ctx.board.pendingOffer?.brief : nil
        let words = [held, ctx.utterance].compactMap { $0 }.joined(separator: " ")
        return BriefReviewSignals(asked: ref.reviewAsked ?? BriefReviewPolicy.asksToReviewFirst(words), unclear: ref.unclear,
                                  detailed: ref.detailedBrief, specified: ref.taskSpecified, opensEmpty: ref.opensEmpty)
    }

    /// A plan Decide holds for the rest of the request waits silently, once per turn. Speaking again cuts this
    /// turn and the words join it (`TurnWords`); silence answers what was said. False when the turn was cut.
    private func waitForRest(_ plan: Decide.TurnPlan, _ ctx: TurnContext) async -> Bool {
        guard plan.waitsForRest, restWaitedTurn != ctx.operationID else { return true }
        restWaitedTurn = ctx.operationID
        let seconds = ctx.thresholds.briefReview.waitSeconds
        trace("request unfinished: held silently up to \(seconds)s op=\(ctx.operationID)")
        let epoch = interruptions
        try? await sleepWithoutStalling(for: .milliseconds(Int(seconds * 1000)))
        guard !Task.isCancelled, interruptions == epoch else {
            trace("request hold ended: the person went on speaking op=\(ctx.operationID)")
            return false
        }
        trace("request hold ran out after \(seconds)s; answering what was said op=\(ctx.operationID)")
        return true
    }

    // MARK: - What is shown

    private struct Presentation {
        let id: String
        let place: PresentationRequest.Place
        let target: Address?
        let placement: Decide.Placement
        var reserved: Address? = nil
        var drawing: Decide.DrawingMode? = nil
        var request: String? = nil
        var way: Decide.ExplainWay? = nil
        var teachingExample: Decide.BoardState.PackWalk? = nil
        var redrawOf: Address? = nil
        /// The drawing is the answer when the plan has no island and no full spoken answer.
        var drawingIsAnswer = true
        var addedByExplain = false
        var holdsSections = false
        var visual: PendingVisual?
        var presented = false
    }

    private static func presentations(of plan: Decide.TurnPlan, pieces: [Decide.Piece]? = nil) -> [Presentation] {
        var out: [Presentation] = []
        for piece in pieces ?? plan.pieces {
            switch piece.content {
            case .island:
                var island = Presentation(id: piece.id, place: .island, target: piece.target,
                                          placement: piece.target.map { .amend($0) } ?? .newIsland,
                                          reserved: piece.reserved, way: piece.way, teachingExample: plan.packWalk)
                island.holdsSections = piece.holdsSections
                out.append(island)
            case let .whiteboard(request):
                // A yes says nothing about what to draw: an accepted offer's drawing is asked in the plan's words.
                let request = plan.intent == .offerReply(.accept) ? request : nil
                let together = piece.id.hasPrefix("sketch:")
                var drawn = Presentation(id: piece.id, place: together ? .whiteboardCollaborate : .whiteboardNamed,
                                         target: piece.target, placement: plan.placement, reserved: piece.reserved,
                                         drawing: piece.drawing ?? .new, request: request, way: piece.way,
                                         teachingExample: plan.packWalk)
                drawn.drawingIsAnswer = !plan.answersOnIsland && plan.voiceBudget != .full
                drawn.redrawOf = plan.redrawOf
                out.append(drawn)
            case .voice, .line, .steps:
                continue
            case .decision:
                // Not rendered on an island yet.
                continue
            }
        }
        guard pieces == nil else { return out }
        for case let .amend(address) in plan.actions where !out.contains(where: { $0.target == address }) {
            out.append(Presentation(id: Decide.Piece.id("island", address), place: .island, target: address,
                                    placement: .amend(address)))
        }
        return out
    }

    /// Whiteboard pieces go once the first sentence is out; an island once the text is complete and the final plan landed.
    private struct ShapedTurn {
        var presentations: [Presentation]
        let question: String
        let operationID: UUID
        let conversation: [ConversationMessage]
        var voiceContext: VoiceContext.Assembled
        var cues: CueTable?
        var speech = ShapedSpeech()
        /// The person reads the reply, so the spoken cuts do not apply.
        var reads = false
        var stream: SpokenShapeStream { speech.stream }
        var replyGuard: ReplyGuard { speech.replyGuard }
        var guardedText: String { speech.guardedText }
        var words: OnlyWordsFilter { speech.words }
        /// A drawing waits for the final plan, so one it withdraws is never requested.
        var finalPending = false
        var withdrawnDraws: Set<Address> = []
        /// A drawing waits for the explain facts, which may change its way or replace it.
        var factsPending = false
        var factsSettled = false
        var factsInForce: Decide.TurnPlan?
        var factsWaitFrom: ContinuousClock.Instant?
        /// Locked by the first picture piece; later revisions may refine the way, never change the owner.
        var pictureOwner: String?
        /// A pack's `picturePlan` decided the owner; no later plan of the turn may move the picture.
        var pictureOwnedByPack = false
        /// While the example form is pending no picture piece is presented.
        var picturePending = false
        var recordOwnedOpening = false
        var pictureAlternative: Decide.TurnPlan?
        var factsWaitCapped = false
        /// A piece is handed on only while the barge-in count is unchanged.
        var epoch = 0
        var presentation: JevAnswers.Presentation?
        var explanation: Decide.Explanation?
        var passages: [BoardPassage] = []
        var recallPassages: [BoardPassage] = []
        /// Jev scores these while the voice speaks; authoring never waits for it.
        var passagesAsked: [BoardPassage] = []
        var passageScores: PassageScores?
        var passageCall: Task<Void, Never>?
        var passageCut = Decide.Thresholds.shipped.authorPassageCut
    }

    private func presentIfReady(push: Push) async {
        guard let turn = shaped, turn.stream.hasSpokenASentence else { return }
        guard !turn.finalPending else { return }
        guard !turn.picturePending else { return }
        if turn.factsPending, !turn.factsWaitCapped {
            let operationID = turn.operationID
            let waitedSoFar = turn.factsWaitFrom.map { $0.duration(to: .now) } ?? .zero
            let left = Self.pictureFactsWait - waitedSoFar
            if left > .zero {
                Task {
                    try? await sleepWithoutStalling(for: left)
                    await self.capFactsWait(operationID: operationID, push: push)
                }
                return
            }
            shaped?.factsWaitCapped = true
        }
        for index in turn.presentations.indices where !turn.presentations[index].presented
            && turn.presentations[index].place != .island {
            if let reserved = turn.presentations[index].reserved, turn.withdrawnDraws.contains(reserved) { continue }
            shaped?.presentations[index].presented = true
            lockPictureOwner("whiteboard", operationID: turn.operationID)
            let gist = OnlyWordsFilter.strip(CueMarkers.strip(turn.stream.spoken))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            await present(turn.presentations[index], of: turn, gist: gist, reply: gist, push: push)
        }
    }

    static let pictureFactsWait: Duration = .milliseconds(1_200)

    private func capFactsWait(operationID: UUID, push: Push) async {
        guard shaped?.operationID == operationID, shaped?.factsPending == true, shaped?.factsWaitCapped == false
        else { return }
        shaped?.factsWaitCapped = true
        trace("picture facts wait capped ms=1200 op=\(operationID)")
        await presentIfReady(push: push)
    }

    private func lockPictureOwner(_ owner: String, operationID: UUID, decidedBy: String? = nil) {
        guard shaped?.operationID == operationID, shaped?.pictureOwner == nil else { return }
        shaped?.pictureOwner = owner
        let decided: String
        if let decidedBy {
            decided = decidedBy
        } else if shaped?.factsInForce != nil {
            decided = "explain_facts"
        } else if shaped?.factsWaitCapped == true {
            decided = "facts_wait_capped"
        } else if shaped?.factsSettled == true {
            decided = "plan_facts_kept"
        } else {
            decided = "plan"
        }
        let waited = shaped?.factsWaitFrom.map { from -> Int in
            let d = from.duration(to: .now)
            return Int(d.components.seconds * 1_000 + d.components.attoseconds / 1_000_000_000_000_000)
        }
        trace("picture owner op=\(operationID) owner=\(owner) decided_by=\(decided)"
              + " waited_ms=\(waited.map(String.init) ?? "none") locked=yes")
    }

    static func packPictureOwner(_ plan: Decide.TurnPlan) -> String? {
        if let note = plan.planNotes.first(where: { $0.contains("[canvas island-plan] pack picture skill=") }) {
            if note.contains("place=whiteboard"), plan.pieces.contains(where: { pictureKind($0) == "whiteboard" }) {
                return "whiteboard"
            }
            if note.contains("place=island"), plan.pieces.contains(where: { pictureKind($0) == "island" }) {
                return "island"
            }
            return nil
        }
        if plan.packWalk != nil, plan.pieces.contains(where: { pictureKind($0) == "whiteboard" }) { return "whiteboard" }
        return nil
    }

    static func pictureKind(_ piece: Decide.Piece) -> String? {
        switch piece.content {
        case .island: piece.holdsSections ? nil : "island"
        case .whiteboard: "whiteboard"
        default: nil
        }
    }

    private func present(_ piece: Presentation, of turn: ShapedTurn, gist: String, reply: String,
                         push: Push) async {
        // A barge-in ended the turn: nothing of it is shown.
        guard !Task.isCancelled, interruptions == turn.epoch else {
            trace("presentation dropped: \(piece.place.rawValue) after a barge-in op=\(turn.operationID)")
            piece.visual?.fail("barge-in")
            return
        }
        trace("presentation requested: \(piece.place.rawValue) placement=\(piece.placement.traceName) "
              + (piece.drawing.map { "drawing=\($0.traceName) " } ?? "") + "op=\(turn.operationID)")
        // A section island beside the pack's walk is not the picture.
        if !piece.holdsSections {
            lockPictureOwner(piece.place == .island ? "island" : "whiteboard", operationID: turn.operationID)
        }
        if piece.place == .island { IslandQueueClock.start(turn.operationID) }
        TurnLedger.mark(turn.operationID, piece.place == .island ? "island_author" : "whiteboard", .queued,
                        fields: ["placement": { if case .amend = piece.placement { "amend" } else { "new" } }(),
                                 "target": piece.placement.traceName])
        if piece.place == .island, piece.placement == .newIsland, let visual = piece.visual {
            if startedIslands?.turn != turn.operationID { startedIslands = (turn.operationID, [:]) }
            startedIslands?.visuals[piece.id] = visual
        }
        let reserved = piece.place == .island ? [] : ReservedCue.extract(from: turn.stream.spoken, table: turn.cues)
        let target = piece.place == .island ? piece.target : nil
        var built = PresentationRequest(
            place: piece.place, question: piece.request ?? turn.question, spokenGist: gist,
            operationID: turn.operationID,
            spokenReply: reply, voiceContext: turn.voiceContext.turnContextBlocks,
            conversation: turn.conversation, anchorIslandID: target?.surface, anchorBlockID: target?.part,
            visual: piece.visual, reservedParts: reserved, placement: piece.placement, drawing: piece.drawing,
            presentation: piece.place == .island ? turn.presentation : nil)
        // Only a section island points its walk at the whiteboard; an exchange island draws its own picture.
        if !piece.holdsSections { built.presentation?.whiteboardSection = nil }
        if piece.place == .island, piece.placement == .newIsland { built.islandID = piece.reserved?.surface }
        // A read reply's new island comes into view even while a walk plays.
        if turn.reads, let id = built.islandID { TypedTurnIslands.note(id) }
        if piece.place != .island { built.walkRoot = piece.reserved }
        built.teachingExample = piece.teachingExample
        built.redrawOf = piece.redrawOf
        built.explanation = piece.way == nil ? nil : turn.explanation
        built.explainPiece = piece.way
        built.drawingIsAnswer = piece.drawingIsAnswer
        built.drawingAddedByExplain = piece.addedByExplain
        let request = built
        // Authoring never waits for Jev's passage scores.
        let scoring = piece.place == .island ? passageScoring(turn) : nil
        // Out of band: the request does not wait behind the reply's text frames.
        if let presenter {
            // One turn's pieces go in order, each only while no barge-in came since the turn started.
            let previous = presentChain?.turn == turn.operationID ? presentChain?.task : nil
            let epoch = turn.epoch
            let visual = piece.visual
            let trace = self.trace
            let task = Task { [weak self] in
                await previous?.value
                var request = request
                if let scoring {
                    request.passages = Self.authorPassages(scoring, trace: trace)
                }
                guard let self, await self.interruptions == epoch else {
                    visual?.fail("barge-in")
                    return
                }
                await presenter(request)
            }
            presentChain = (turn.operationID, task)
        } else {
            var request = request
            if let scoring {
                request.passages = Self.authorPassages(scoring, trace: trace)
            }
            await push(PresentationRequestFrame(request))
        }
    }

    /// Explain facts landing mid-reply revise the plan; the rest of the reply keeps to the gist and no follow-up line is said.
    private func factsLanded(_ outcome: ExplainFacts, start: Decide.TurnPlan, _ ctx: TurnContext,
                             gate: ResponseReleaseGate, push: Push, speaking: Bool) async -> Decide.TurnPlan? {
        guard let turn = shaped, turn.operationID == ctx.operationID, interruptions == turn.epoch,
              !turn.factsSettled else { return nil }
        shaped?.factsSettled = true
        shaped?.factsPending = false
        guard let explained = outcome.plan else {
            trace(outcome.traceLine(operationID: ctx.operationID, applied: "none"))
            await presentIfReady(push: push)
            return nil
        }
        if Self.islandKeepsPicture(start: start, explained: explained) {
            trace("explain facts: island answer keeps its picture on the island op=\(ctx.operationID)")
            trace(outcome.traceLine(operationID: ctx.operationID, applied: "none"))
            await presentIfReady(push: push)
            return nil
        }
        let shown = Set(turn.presentations.filter { $0.place == .island || $0.presented }.map(\.id))
        var revision = Decide.revise(pause: start, final: explained, shown: shown, pauseRan: true)
        if speaking {
            revision.followUp = nil
            if !turn.reads, explained.voiceBudget == .gistAndNudge,
               ![.gistAndNudge, .oneAcknowledgingLine, .short].contains(start.voiceBudget) {
                shaped?.speech.narrow(to: .gist)
                revision.plan.voiceBudget = .gistAndNudge
                trace("voice budget narrowed to the gist for the explanation op=\(ctx.operationID)")
            }
        }
        let inForce = await apply(revision, to: start, ctx, gate: gate, push: push, explainAdded: true)
        // Read the way from the revised plan: when only the way changes, `inForce` is the start plan, which has none.
        if shaped?.operationID == ctx.operationID {
            for index in shaped?.presentations.indices ?? 0..<0 where shaped?.presentations[index].presented == false {
                guard let id = shaped?.presentations[index].id,
                      let piece = revision.plan.pieces.first(where: { $0.id == id }) else { continue }
                shaped?.presentations[index].way = piece.way
            }
            shaped?.factsInForce = inForce
        }
        traceFactsWait(ctx.operationID)
        trace(outcome.traceLine(operationID: ctx.operationID, applied: "late"))
        await presentIfReady(push: push)
        return inForce
    }

    /// An answer on an island keeps its picture there; explain facts add no whiteboard drawing beside it.
    static func islandKeepsPicture(start: Decide.TurnPlan, explained: Decide.TurnPlan) -> Bool {
        guard start.answersOnIsland else { return false }
        let had = Set(start.pieces.map(\.id))
        return explained.pieces.contains { piece in
            guard !had.contains(piece.id), case .whiteboard = piece.content else { return false }
            return true
        }
    }

    private func traceFactsWait(_ operationID: UUID) {
        guard shaped?.operationID == operationID, let from = shaped?.factsWaitFrom else { return }
        shaped?.factsWaitFrom = nil
        let waited = from.duration(to: .now)
        let ms = Int(waited.components.seconds * 1_000 + waited.components.attoseconds / 1_000_000_000_000_000)
        let drawing = shaped?.presentations.first { !$0.presented && $0.place != .island }
        trace("drawing waited for explain facts ms=\(ms) way=\(drawing?.way?.rawValue ?? "none") op=\(operationID)")
    }

    private func finalLanded(_ final: Decide.TurnPlan, pause: Decide.TurnPlan, announced: Set<String>,
                             operationID: UUID, push: Push) async {
        guard shaped?.operationID == operationID, shaped?.finalPending == true else { return }
        let presented = shaped?.presentations.filter(\.presented).map(\.id) ?? []
        let revision = Decide.revise(pause: pause, final: final, shown: announced.union(presented), pauseRan: true)
        let withdrawn = revision.withdrawn.compactMap { if case let .draw(address) = $0 { address } else { nil } }
        shaped?.withdrawnDraws.formUnion(withdrawn)
        shaped?.finalPending = false
        if !withdrawn.isEmpty {
            trace("final plan withdrew the drawing at \(withdrawn.map(\.traceName)); not requested op=\(operationID)")
            cancelExampleIfWithdrawn(operationID)
        }
        await presentIfReady(push: push)
    }

    /// `replyRules` ends the cached prefix, so only the turn's brief is read new on each reply.
    static func adding(_ text: String, to context: VoiceContext.Assembled) -> VoiceContext.Assembled {
        let boundary = max(0, min(context.cacheablePrefixLength, context.prompt.count))
        var stable = String(context.prompt.prefix(boundary))
        let live = String(context.prompt.dropFirst(boundary))
        if !stable.contains(replyRules) { stable += (stable.isEmpty ? "" : "\n\n") + replyRules + "\n\n" }
        var added = VoiceContext.Assembled(
            prompt: stable + live + "\n\n" + text,
            cacheablePrefixLength: stable.count,
            hasFacts: context.hasFacts
        )
        added.memoryVersion = context.memoryVersion
        added.memoryText = context.memoryText
        added.memoryCharacters = context.memoryCharacters
        added.droppedMemoryEntries = context.droppedMemoryEntries
        added.summaryText = context.summaryText
        added.inFlightText = context.inFlightText
        added.images = context.images
        added.seesImages = context.seesImages
        added.attachments = context.attachments
        return added
    }

    /// The board's skill sessions after the turn's actions ran; the turn-start snapshot only names the board.
    static func skillsAfterActions(_ ctx: TurnContext)
        -> (brainstorm: BrainstormSession?, decision: DecisionSession?, agentRun: AgentRunSession?) {
        let board = TurnRecords.record(for: ctx.operationID)?.boardID ?? ctx.board.brainstorm?.board
            ?? ctx.board.agentRun?.board ?? ctx.board.decision?.board
        guard let board else { return (ctx.board.brainstorm, ctx.board.decision, ctx.board.agentRun) }
        return (BrainstormStore.shared.session(board: board), DecisionStore.shared.session(board: board),
                AgentRunStore.shared.session(board: board))
    }

    /// Read before the voice speaks; a route question the app asks later corrects the reply.
    private func dispatchGoesOutAlone(_ ref: Decide.TaskRef, _ ctx: TurnContext) -> Bool {
        let (_, fields) = Decide.Words.dispatchBrief(for: ctx.utterance)
        if VoiceTool.iterations(in: fields) > 1 { return false }
        if ctx.board.capabilities.hasFolders, ctx.thresholds.briefReview.decide(briefSignals(ref, ctx)).opens {
            return false
        }
        return !HandOffLine.dispatchAsksFirst()
    }

    // MARK: - The voice reply

    /// Returns the final plan when it replaced `plan` whole before first audio; the caller runs it instead.
    @discardableResult
    private func respond(_ plan: Decide.TurnPlan, ran: [Decide.Action], late: Task<Decide.TurnPlan, Never>?,
                         _ ctx: TurnContext, push: Push) async -> Decide.TurnPlan? {
        let requestFrame = LLMRequestFrame(
            messages: Self.modelMessages(ctx.request.messages, canvasRepeats: canvasRepeats, noiseTurns: noiseTurns,
                                         keepLastRepeat: false),
            userUtterance: ctx.request.userUtterance, operationID: ctx.request.operationID)
        var presentations = Self.presentations(of: plan)
        if let added = explainAdded, added.turn == ctx.operationID {
            for index in presentations.indices where added.ids.contains(presentations[index].id) {
                presentations[index].addedByExplain = true
            }
        }
        let whiteboardTurn = presentations.contains { $0.place != .island }
        let read = cueTable
        var cues = Self.targetedCueTable(plan: plan, whiteboardTurn: whiteboardTurn, anchor: ctx.anchor) {
            read?($0, $1)
        }
        // A flowchart walk's cue table holds every box, past the usual cap.
        if plan.voiceBudget == .walk, let walk = plan.walk, let groups = Self.flowGroups(walk, board: ctx.board) {
            cues = CueTable(rows: groups.joined().compactMap { box in
                guard let key = box.part, CueTable.isOfferableKey(key) else { return nil }
                return CueTable.Row(key: key, address: box,
                                    label: "FlowNode \"" + (Self.flowBoxName(box, board: ctx.board) ?? key) + "\"")
            })
        }
        // A walk's steps move a skill island, which drops every other cue: only cues on the walk's surface count.
        if plan.voiceBudget == .walk, let walk = plan.walk { cues?.walkSurface = walk.root.surface }
        // An answer on a walk frame points only at the frame's parts, which pass a skill island too.
        if let frame = plan.answersOnFrame {
            cues = frame.cues.isEmpty ? nil : frame.cues
            cues?.walkSurface = frame.root?.surface ?? frame.island
        }
        let started = presentations.flatMap { piece -> [Decide.Action] in
            plan.actions.filter {
                switch $0 {
                case let .openIsland(address), let .draw(address): address == plan.pieces.first { $0.id == piece.id }?.reserved
                case let .amend(address): address == piece.target
                default: false
                }
            }
        }
        // New work goes out before the prompt, so the voice is told the run's real state and says the hand-off in the same reply;
        // a question loop's send too, so its outcome is on the turn record. Other hands-off plans send after it.
        let earlyLookups = !Self.handsOffWithVoice(plan) || plan.voiceBudget == .answerAndCheck
            || Self.startsDeeperCheck(plan) || Self.sendsPackDeepRun(plan) || Self.loopSendsWithVoice(plan)
            ? plan.actions.filter { if case .dispatch = $0 { true } else { false } } : []
        let lookups = earlyLookups.isEmpty && Self.handsOffWithVoice(plan)
            ? plan.actions.filter { switch $0 { case .dispatch, .send, .reroute: true; default: false } } : []
        // The voice owns the one hand-off line, so the dispatcher says none; only when every new dispatch goes out alone.
        let newDispatches = (earlyLookups + lookups).compactMap { action -> Decide.TaskRef? in
            if case let .dispatch(ref) = action { return ref }
            return nil
        }
        let dispatchHeld = newDispatches.contains { !dispatchGoesOutAlone($0, ctx) }
        let voiceOwnsHandOff = !newDispatches.isEmpty && !dispatchHeld
        if voiceOwnsHandOff { HandOffLine.voiceOwns(requestFrame.operationID) }
        if !newDispatches.isEmpty {
            trace("hand-off owner op=\(requestFrame.operationID) owner=\(voiceOwnsHandOff ? "voice" : "dispatcher")"
                  + " held=\(dispatchHeld ? "yes" : "no")")
        }
        if !earlyLookups.isEmpty {
            await runWorkActions(earlyLookups, plan: plan, ctx, gate: ResponseReleaseGate(initiallyOpen: true), push: push,
                                 announces: false)
            trace("background work sent before the voice op=\(ctx.operationID) actions=\(earlyLookups.count)")
        }
        let browserTab = plan.intent == .openBrowser
            ? plan.actions.first { if case .openBrowserTab = $0 { true } else { false } } : nil
        // With a `spoken_gist`, the gist is spoken as written; the voice writes only the lead-in and closing lines.
        let waitedGist = await Self.waitForOpeningGist(plan, board: ctx.board, trace: trace)
        if plan.authorSkill != nil || plan.skillSection != nil || plan.answersFeedback {
            trace("voice opening check subject=\(ctx.board.openingSubject ?? "none")"
                  + " given=\(ctx.board.openingGiven ? "yes" : "no")"
                  + " opening=\(plan.skillSection?.opening == true ? "yes" : "no") op=\(requestFrame.operationID)")
        }
        let spokenGist = plan.answersFeedback ? nil : Self.spokenGistToSay(plan, board: ctx.board, waited: waitedGist)
        let walksAfterReply = plan.skillSection?.walksLoop == true
        let gistScene = walksAfterReply && plan.skillSection?.scene != nil ? ctx.board.userScene : nil
        var gistFrame: String?
        if spokenGist != nil {
            let role = walksAfterReply ? (gistScene != nil ? "voice_gist_frame_walk_scene" : "voice_gist_frame_walk")
                : "voice_gist_frame"
            gistFrame = Self.skillPrompt(plan, role, filling: ["scene": Self.sceneMaterial(gistScene)]) ?? ""
            trace("voice gist as written op=\(requestFrame.operationID) walk=\(walksAfterReply ? "step" : "none")")
        }
        // A turn that asked for a picture and makes none says so.
        let noPicture = !Self.makesPicture(plan, ran: ran + started, board: ctx.board)
        let askedPicture = Self.asksForPicture(plan, text: ctx.turn.text)
        let noPictureAsked = noPicture && askedPicture && !Self.asksBeforePicture(plan)
        if noPictureAsked { trace("voice no picture op=\(requestFrame.operationID) asked=yes") }
        var prompt = Self.voicePrompt(plan, ran: ran + started + earlyLookups + lookups + [browserTab].compactMap { $0 },
                                      board: ctx.board,
                                      canRecall: retriever != nil, questionDropped: ctx.questionDropped,
                                      placeOpen: factsWaits[ctx.call] != nil,
                                      voiceOwnsHandOff: voiceOwnsHandOff, dispatchHeld: dispatchHeld,
                                      noPictureAsked: noPictureAsked, gistFrame: gistFrame)
        if walksAfterReply, plan.skillSection?.scene != nil, let island = plan.skillSection?.island {
            let ownLine = spokenGist != nil && gistScene != nil
            PresentationSkillRegistry.shared.setWalkSceneMode(ownLine: ownLine, walking: island)
            trace("voice scene mode op=\(requestFrame.operationID) island=\(island)"
                  + " scene=\(ownLine ? "own line after the reply" : "inside the reply")")
        }
        if plan.queuesForDeepRun != nil {
            trace("voice queued question op=\(requestFrame.operationID) skill=\(plan.authorSkill ?? "none")")
        }
        // The voice reads the skills as this turn's actions left them, and what those actions did only from their
        // outcomes on the turn record.
        let outcomes = TurnRecords.outcomes(for: ctx.operationID).filter(\.isSkillStep)
        if !outcomes.isEmpty {
            prompt += "\n" + TurnRecord.Outcome.voiceBlock(outcomes)
            trace("voice outcomes op=\(requestFrame.operationID) "
                  + outcomes.map { "\($0.part):\($0.state)" }.joined(separator: ","))
        }
        let skills = Self.skillsAfterActions(ctx)
        if let session = skills.brainstorm, session.isLive {
            prompt += "\n" + session.voiceContext
            trace("voice brainstorm op=\(requestFrame.operationID) phase=\(session.phase.rawValue)"
                  + " open=\(session.openQuestions.count) asked=\(session.askedID ?? "none")")
        }
        if let session = skills.decision, session.isLive {
            prompt += "\n" + session.voiceContext
            trace("voice decision op=\(requestFrame.operationID) phase=\(session.phase.rawValue)"
                  + " options=\(session.options.count) picked=\(session.picked ?? "none")")
        }
        if let run = skills.agentRun, run.isLive {
            prompt += "\n" + run.voiceContext
            trace("voice agent run op=\(requestFrame.operationID) phase=\(run.phase.rawValue)"
                  + " open=\(run.openQuestions.count) asked=\(run.askedID ?? "none")")
        } else if let run = skills.agentRun,
                  let board = run.runningContext(work: ctx.board.agentRunWork) {
            prompt += "\n" + board
            trace("voice agent run board op=\(requestFrame.operationID) phase=\(run.phase.rawValue)"
                  + " helpers=\(max(0, (run.helpers?.helpers.count ?? 1) - 1)) tell=\(run.tellHelper.map(String.init) ?? "none")")
            let now = Date()
            let personTurn = plan.source != .event
            AgentRunStore.shared.update(board: run.board, only: run.id) { held in
                if personTurn, held.tellHelper != nil, held.tellHeardAt == nil, held.tellLive(now: now) {
                    held.tellHeardAt = now
                }
            }
        }
        if let task = plan.voiceTask, !task.isEmpty {
            prompt += "\n" + task
            trace("voice task op=\(requestFrame.operationID) chars=\(task.count)")
        }
        // The view stays where the person works, so the voice says where the result is.
        if let look = plan.camera.tellToLook {
            prompt += "\nThe view stays where the person is working. Say where the result is, in one short line: " + look
            trace("voice tell to look op=\(requestFrame.operationID)")
        }
        if let answer = plan.sourceAnswer {
            prompt += "\n" + answer.passages
            trace("source answer op=\(requestFrame.operationID) island=\(answer.island ?? "none")"
                  + " section=\(answer.section ?? "none") hits=\(answer.hitsLine) verdict=\(answer.verdict ? "yes" : "no")"
                  + " voice_passages_chars=\(answer.passages.count)")
        }
        if let frame = plan.answersOnFrame {
            prompt += "\n" + frame.promptBlock
            trace("voice frame answer op=\(requestFrame.operationID) \(frame.traceName) rows=\(frame.cues.rows.count)")
        }
        // The sections that exist on the island, not the pack's declared anchors.
        if let screen = Self.onScreenBlock(plan, ran: ran + started, board: ctx.board,
                                           includeFacts: plan.answersOnFrame == nil && !Self.preparesTeachingWalk(plan)) {
            prompt += "\n" + screen.text
            trace("voice on screen op=\(requestFrame.operationID) \(screen.trace)")
        }
        if Self.toldBackgroundState(plan, board: ctx.board) {
            let items = TurnLedger.background(op: requestFrame.operationID)
            // A run is in the ledger only once the agent starts: a dispatch that goes out alone is told as starting.
            prompt += "\n" + Self.backgroundStateBlock(items,
                                                      handedThisTurn: voiceOwnsHandOff && earlyLookups.contains {
                                                          if case .dispatch = $0 { true } else { false }
                                                      })
            trace("voice background state op=\(requestFrame.operationID) "
                  + (items.isEmpty ? "none" : items.map { "\($0.name):\($0.state.rawValue)\($0.thisTurn ? ":this_turn" : "")" }
                      .joined(separator: ","))
                  + " voice_owns_hand_off=\(voiceOwnsHandOff ? "yes" : "no")")
        }
        if let note = Self.cutReplyNote(ctx.request.messages) { prompt += "\n" + note }
        if let tasks = Self.taskContext(plan, board: ctx.board) { prompt += "\n" + tasks }
        var liveTabs: [BrowserTabSummary] = []
        if browserTab != nil, let browserTabs {
            let ids = [ctx.board.islandInView].compactMap { $0 }
                + ctx.board.places.filter { $0.kind == .island }.map(\.address.surface)
            liveTabs = await browserTabs.liveTabs(among: ids)
            if let block = Self.browserTabsBlock(liveTabs) { prompt += "\n" + block }
        }
        let planSentences = Self.planSentences(prompt)
        trace("voice plan lines op=\(requestFrame.operationID) "
              + prompt.split(separator: "\n").joined(separator: " | "))
        if let cues, spokenGist == nil {
            prompt += "\n" + cues.promptBlock
            trace("cue prompt rows=\(cues.rows.count) bytes=\(cues.promptBlock.utf8.count)")
        }
        if plan.grounding == .uncovered, retriever != nil, !Self.opensBrowserTab(plan) {
            trace("voice nudge: grounding uncovered op=\(requestFrame.operationID)")
        }
        // Page steps only while "Browse websites by voice (experimental)" is on.
        var pageTab: String?
        var pageTools: [VoiceTool] = []
        if browserTab == nil, ctx.thresholds.browsesWebByVoice, let browserTabs, let tabID = ctx.board.islandInView,
           let snapshot = await browserTabs.latestSnapshot(tabID: tabID), !snapshot.isEmpty {
            let block = Self.browserPageBlock(snapshot)
            prompt += "\n" + block.text
            pageTab = tabID
            pageTools = VoiceTool.browserPage
            trace("browser voice tools offered tab=\(tabID) tools=\(pageTools.map(\.name).joined(separator: ",")) "
                  + "snapshot lines=\(block.lines) op=\(requestFrame.operationID)")
        }
        let tools: [VoiceTool] = (retriever != nil ? [.recall] : []) + (browserTab != nil ? [.openBrowserTab] : [])
            + pageTools
        let urlRequest: HTTPRequest
        do {
            let context = Self.adding(prompt, to: ctx.context)
            urlRequest = try VoiceRequest.build(
                credential: credential, context: context,
                messages: requestFrame.messages, model: model, streaming: true, tools: tools)
            let messageChars = requestFrame.messages.reduce(0) { $0 + $1.text.count }
            trace("voice prompt op=\(requestFrame.operationID) chars=\(context.prompt.count + messageChars)"
                  + " system=\(context.prompt.count) messages=\(messageChars) loop=\(plan.loopSpeaks)")
        } catch {
            await push(LLMResponseEndFrame(stopReason: "error"))
            await push(OutcomeFrame(outcome: .failed(
                "Could not build the model request: \(error.localizedDescription)")))
            return nil
        }
        // Nothing waits on the visual; a look offer takes its address once shown.
        var visual: PendingVisual?
        if let index = presentations.firstIndex(where: { $0.place == .island || $0.place == .whiteboardCollaborate }) {
            visual = PendingVisual()
            presentations[index].visual = visual
        }
        // This turn's own words, not the earlier turn the continuation rule merged in.
        shaped = ShapedTurn(presentations: presentations, question: ctx.turn.text,
                            operationID: requestFrame.operationID, conversation: requestFrame.messages,
                            voiceContext: ctx.context, cues: cues,
                            speech: ShapedSpeech(planSentences: planSentences,
                                                 limit: .limit(for: plan, reads: reads(ctx.turn)),
                                                 agentClaims: Self.sendsWork(plan) ? nil
                                                     : .init(fallback: Self.noAgentSentLine),
                                                 // A held offer is a question the reply must end on; the budget never cuts it.
                                                 keepsQuestion: ctx.board.guideTour || plan.offer != nil),
                            reads: reads(ctx.turn))
        let epoch = interruptions
        shaped?.epoch = epoch
        if plan.sourceAnswer != nil, let record = ctx.board.source {
            shaped?.speech.citationLabels = record.units.map(\.label)
        }
        if noPicture { shaped?.speech.dropsPictureClaims = true }
        shaped?.presentation = plan.presentation
        shaped?.explanation = plan.explanation
        if let owner = Self.packPictureOwner(plan) {
            shaped?.pictureOwnedByPack = true
            lockPictureOwner(owner, operationID: requestFrame.operationID, decidedBy: "pack")
        }
        if let alternative = plan.pictureIfExchange {
            shaped?.picturePending = true
            shaped?.pictureOwnedByPack = true
            shaped?.pictureAlternative = alternative
        }
        if let turn = shaped {
            startExampleEarly(turn, voiceSpeaksScene: Self.voiceSpeaksScene(plan), turnAt: ctx.turn.at)
        }
        let recordOwnedOpening = Self.recordOwnsTeachingOpening(plan)
            && ExampleWriterTasks.shared.existing(requestFrame.operationID) != nil
        shaped?.recordOwnedOpening = recordOwnedOpening
        if shaped?.picturePending == true { watchPendingPicture(ctx, push: push) }
        shaped?.passages = ctx.passages
        shaped?.passageCut = ctx.thresholds.authorPassageCut
        // Asks with the turn's words, not the reply, so it runs while the voice speaks.
        if presentations.contains(where: { $0.place == .island }) {
            startPassageScoring(ctx, messages: requestFrame.messages, operationID: requestFrame.operationID)
        }
        // A revision never withdraws an island the voice announced; a drawing counts only once requested.
        let announced = Set(presentations.filter { $0.place == .island }.map(\.id))
        let operationID = requestFrame.operationID
        var finalWatch: Task<Void, Never>?
        if let late, !ctx.lateKeepsPause, presentations.contains(where: { $0.place != .island }) {
            shaped?.finalPending = true
            finalWatch = Task { [weak self] in
                let final = await late.value
                await self?.finalLanded(final, pause: plan, announced: announced, operationID: operationID,
                                        push: push)
            }
        }
        var factsWatch: Task<Void, Never>?
        defer {
            finalWatch?.cancel()
            factsWatch?.cancel()
            // Only this turn's state: a turn started after a barge-in owns `shaped`.
            if shaped?.operationID == operationID {
                for piece in shaped?.presentations ?? [] where !piece.presented { piece.visual?.fail("not presented") }
                shaped = nil
            }
        }
        // The cue stage resolves keys against exactly the table sent.
        await push(CueTableFrame(table: cues))
        if let visual { await push(HoldTargetFrame(turn: requestFrame.operationID, visual: visual)) }
        let gate = ResponseReleaseGate(initiallyOpen: true)
        await gate.begin(push: push)
        // Called once, on the reply's first result or failure; false when nothing opened for want of an http(s) URL.
        func openBrowserTab(named site: String?, tab: String? = nil) async -> Bool {
            guard browserTab != nil else { return true }
            guard let address = site.flatMap(PreviewBrowserURLPolicy.address(forInput:)) else {
                return false
            }
            let opened = address.absoluteString
            let tabs = liveTabs
            let live = { (id: String?) -> String? in id.flatMap { id in tabs.contains { $0.id == id } ? id : nil } }
            let chosen = live(tab).map { (id: $0, from: "") } ?? live(plan.browserTarget).map { (id: $0, from: " (jev)") }
            if let chosen, let browserTabs, await browserTabs.load(address, inTab: chosen.id) {
                trace("browser tab: target=existing \(chosen.id)\(chosen.from) url source=voice url=\(opened) "
                      + "op=\(ctx.operationID)")
                return true
            }
            trace("browser tab: target=new url source=voice url=\(opened) "
                  + (tab.map { "asked tab=\($0) " } ?? "") + "op=\(ctx.operationID)")
            await runWorkActions([.openBrowserTab(opened)], plan: plan, ctx, gate: gate, push: push)
            return true
        }
        let facts = factsWaits[ctx.call]
        if let facts {
            if presentations.contains(where: { $0.place != .island }) {
                shaped?.factsPending = true
                shaped?.factsWaitFrom = .now
            }
            factsWatch = Task { [weak self] in
                let outcome = await facts.task.value
                // Cancelled at the pass after a recall: later facts revise that pass's plan instead.
                guard !Task.isCancelled else { return }
                _ = await self?.factsLanded(outcome, start: plan, ctx, gate: gate, push: push, speaking: true)
            }
        }
        do {
            trace("voice request sent \(Int(Date().timeIntervalSince(ctx.turn.at) * 1_000))ms after the turn was read "
                  + "op=\(requestFrame.operationID)")
            TurnStages.stamp("reply→sent", requestFrame.operationID)
        }
        if let line = TurnStages.take(requestFrame.operationID) { trace(line) }

        var result: StreamResult
        // A process turn whose explain facts are still out says the fixed holding line; the voice model is not called.
        let holding = facts != nil && plan.voiceBudget == .oneAcknowledgingLine
            && plan.pieces.contains { if case .steps = $0.content { true } else { false } }
        let streamed: StreamOutcome
        if recordOwnedOpening {
            // The voice speaks the pack's opening first; the walk opens inside that scene.
            trace("teaching opening owner=voice voice_call=yes op=\(operationID)")
        }
        var sourceShared: StreamResult?
        var voiceRequest = urlRequest
        if !holding, let answer = plan.sourceAnswer,
           let record = ctx.board.source, SourceAnswerWriterHook.shared.current != nil {
            sourceShared = await speakSourceAnswer(answer, record: record, gate: gate, push: push,
                                                   operationID: "\(requestFrame.operationID)")
            if sourceShared == nil, !Task.isCancelled {
                let line = Self.noPictureLine(asked: askedPicture)
                if let rebuilt = try? VoiceRequest.build(
                    credential: credential, context: Self.adding(prompt + "\n" + line, to: ctx.context),
                    messages: requestFrame.messages, model: model, streaming: true, tools: tools) {
                    voiceRequest = rebuilt
                }
                shaped?.speech.dropsPictureClaims = true
                trace("voice no picture op=\(requestFrame.operationID) source_answer=missing asked=\(askedPicture ? "yes" : "no")")
            }
        }
        if holding {
            trace("process holding line: explain facts still out, the voice is not called op=\(operationID)")
            await gate.line(Self.processHoldingLine, push: push)
            streamed = .done(StreamResult(text: Self.processHoldingLine, spokenText: Self.processHoldingLine))
        } else if let shared = sourceShared {
            // One answer owns both speech and the source section.
            streamed = Task.isCancelled ? .cancelled : .done(shared)
        } else if Task.isCancelled {
            streamed = .cancelled
        } else if let gist = spokenGist {
            switch await consume(voiceRequest, push: push, speaking: false, operationID: requestFrame.operationID,
                                 pass: "gist") {
            case .cancelled:
                streamed = .cancelled
            case let .failed(reason):
                trace("voice gist frame failed op=\(operationID) reason=\(reason); the gist alone is said")
                await gate.line(gist, push: push)
                Self.noteOpening(board: ctx.board, trace: trace, operationID: "\(operationID)")
                streamed = .done(StreamResult(text: gist, spokenText: gist))
            case let .done(frame):
                let lines = Self.gistFrameLines(frame.text)
                let lead = lines.first.flatMap { Self.isShortLeadIn($0) ? $0 : nil }
                var rest = Array(lines.dropFirst())
                // The scene is not dropped as an echo of the gist.
                let scene: String? = gistScene != nil && rest.count >= 3 ? rest.removeFirst() : nil
                let closings = rest.filter { !Self.echoesGist($0, gist: gist) }
                let closing = closings.first
                let offer = walksAfterReply ? closings.dropFirst().first : nil
                // The walk says the scene, so the view moves to `#experience` when it plays, not at the reply's first word.
                let walkIsland = walksAfterReply ? plan.skillSection?.island : nil
                let prelude: [String]? = scene.flatMap { scene in
                    walkIsland.map { _ in [scene, closing].compactMap { $0 } }
                }
                if let prelude, let walkIsland {
                    PresentationSkillRegistry.shared.holdWalkPrelude(prelude, walking: walkIsland)
                }
                let said = (prelude != nil ? [lead, gist] : [lead, gist, scene, closing])
                    .compactMap { $0 }.joined(separator: " ")
                trace("voice gist scene op=\(operationID) asked=\(gistScene != nil) said=\(scene != nil)"
                      + " chars=\(scene?.count ?? 0) by=\(prelude != nil ? "walk" : "reply")")
                await gate.line(said, push: push)
                if let offer, let island = plan.skillSection?.island {
                    PresentationSkillRegistry.shared.holdWalkOffer(offer, walking: island)
                }
                Self.noteOpening(board: ctx.board, trace: trace, operationID: "\(operationID)")
                trace("voice gist said op=\(operationID) lead=\(lead ?? "none") gist_chars=\(gist.count)"
                      + " closing=\(closing ?? "none") offer_held=\(offer == nil ? "no" : "yes")")
                streamed = .done(StreamResult(text: said, spokenText: said))
            }
        } else if let whole = ctx.lateWhole, late != nil {
            // First audio starts with the stream's first text; a differing final plan before then stops the stream and is used whole.
            let start = ReplyStart()
            let canRecall = retriever != nil
            let stream = Task {
                await self.consume(voiceRequest, push: push, speaking: true, responseGate: gate, canRecall: canRecall,
                                   start: start, operationID: requestFrame.operationID)
            }
            let watch = Task {
                if await whole.value != nil, await start.replaceIfSilent() { stream.cancel() }
            }
            streamed = await withTaskCancellationHandler { await stream.value } onCancel: { stream.cancel() }
            watch.cancel()
            if await !start.textArrived(), !Task.isCancelled, let final = await whole.value {
                await traceLatePath(ctx, "replaced before audio")
                return final
            }
        } else {
            streamed = await consume(voiceRequest, push: push, speaking: true, responseGate: gate,
                                     canRecall: retriever != nil, operationID: requestFrame.operationID)
        }
        switch streamed {
        case .cancelled:
            late?.cancel()
            return nil
        case let .failed(reason):
            late?.cancel()
            TraceEvents.decision("turn_error", ["stage": .string("voice_reply"), "reason": .string("stream_failed")])
            if browserTab != nil { trace("browser tab: no url, voice failed op=\(ctx.operationID)") }
            await push(LLMResponseEndFrame(stopReason: "error"))
            await push(OutcomeFrame(outcome: .failed(reason)))
            return nil
        case let .done(first):
            result = first
        }
        // A spoken source answer cannot be recalled, so the trace and the judge check it against its passages.
        if let answer = plan.sourceAnswer, let record = ctx.board.source {
            let counts = record.claimCounts(result.text)
            let bad = record.badLocators(result.text)
            let numbers = record.numbersNotInCited(result.text, hits: answer.hits)
            var line = "source claims op=\(requestFrame.operationID) sentences=\(counts.sentences)"
                + " located=\(counts.located) unlocated=\(counts.unlocated) bad_locators=[\(bad.joined(separator: ","))]"
                + " numbers_unmatched=[\(numbers.joined(separator: ","))]"
            if answer.verdict {
                let lower = result.text.lowercased()
                let cited = ["verification", "verified", "ci", "checks", "tested", "pr body", "not checked"]
                    .contains { lower.contains($0) }
                line += " verdict=yes verification_cited=\(cited ? "yes" : "no")"
            }
            trace(line)
        }
        let toolStarted = Date()
        let voiceTool = result.toolName ?? "none"
        let promised = SpokenShape.containsPromise(result.text)
        var retriedForAnswer = false
        var asksWhichPage = false

        // The tab opens before a recall or retry, so neither holds it up.
        if browserTab != nil {
            var site: String?
            var tab: String?
            if result.toolName == VoiceTool.openBrowserTab.name {
                let arguments = Self.decode(toolJSON: result.toolJSON ?? "")
                site = arguments[VoiceTool.browserURLKey]
                tab = arguments[VoiceTool.browserTabKey].flatMap { $0.isEmpty ? nil : $0 }
                result.toolName = nil
                result.toolJSON = nil
            }
            asksWhichPage = await !openBrowserTab(named: site, tab: tab)
        }

        // Runs off the turn: a submit waits up to a minute for the person.
        if let tabID = pageTab, let browserTabs, let name = result.toolName,
           VoiceTool.browserPage.contains(where: { $0.name == name }) {
            let arguments = Self.decode(toolJSON: result.toolJSON ?? "")
            result.toolName = nil
            result.toolJSON = nil
            let trace = self.trace
            trace("browser voice step \(name) tab=\(tabID) op=\(operationID)")
            Task { @MainActor in
                let outcome = await browserTabs.runVoiceTool(name, arguments: arguments, tabID: tabID)
                trace("browser voice step \(name) done error=\(outcome.isError) "
                      + "line=\(outcome.text.prefix(while: { $0 != "\n" })) op=\(operationID)")
            }
            if result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               result.spokenText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                await gate.line(Self.browserStepLine, push: push)
                result.text = Self.browserStepLine
                result.spokenText = Self.browserStepLine
            }
        }

        var recalledContext: VoiceContext.Assembled?
        if result.toolName == VoiceTool.recall.name {
            let query = Self.decode(toolJSON: result.toolJSON ?? "")[VoiceTool.queryKey] ?? ""
            if let line = Self.lookupLine(query: query,
                                          spokenSoFar: result.spokenText
                                              + CueMarkers.strip(shaped?.stream.spoken ?? ""),
                                          searches: retriever != nil) {
                await gate.line(line, push: push)
            }
            let recalled = await answerFromRecall(requestFrame, call: ctx.call, first: result,
                                                  baseContext: ctx.baseContext,
                                                  push: push, responseGate: gate, turnPlan: prompt)
            switch recalled.outcome {
            case .cancelled:
                late?.cancel()
                return nil
            case let .failed(reason):
                late?.cancel()
                await push(LLMResponseEndFrame(stopReason: "error"))
                await push(OutcomeFrame(outcome: .failed(reason)))
                return nil
            case let .done(answered):
                result = answered
                recalledContext = recalled.context
            }
        } else if let name = result.toolName {
            trace("respond: ignoring \(name), which the voice was not offered")
            result.toolName = nil
            result.toolJSON = nil
        }

        if plan.actions.contains(where: { if case .draw = $0 { true } else { false } }) || plan.answersOnFrame != nil {
            let refers = Self.claimsPersonAction(result.text, personEdits: !ctx.board.editNotes.isEmpty)
            trace("first teach line op=\(requestFrame.operationID) refers_to_person=\(refers ? "yes" : "no")"
                  + " chars=\(result.text.count)")
        }
        var tail = shaped?.speech.finish() ?? ""
        if shaped?.words.removedMarkup == true {
            trace("only-words filter op=\(requestFrame.operationID) removed markup from the reply")
        }
        if let dropped = shaped?.replyGuard.dropped, dropped > 0 {
            trace("reply guard op=\(requestFrame.operationID) dropped=\(dropped) sentences")
        }
        let agentClaims = shaped?.replyGuard.agentClaims ?? []
        for claim in agentClaims {
            trace("reply guard op=\(requestFrame.operationID) removed agent claim: \(claim)")
        }
        // Past the budget: not spoken and not in the reply the next turn reads.
        if let cut = shaped?.replyGuard.cut, !cut.isEmpty {
            let keptQuestion = shaped?.replyGuard.keptQuestion == true ? " kept_question=true" : ""
            trace("reply guard op=\(requestFrame.operationID) budget=\(plan.voiceBudget.traceName) "
                  + "cut=\(cut.count)\(keptQuestion) sentences: \(cut.joined(separator: " "))")
            result.text = OnlyWordsFilter.strip(CueMarkers.strip(shaped?.guardedText ?? ""))
            // A reply cut for a walk keeps the rest: dropped when the walk starts, said when it fails.
            if let walk = Self.walkHoldingCut(plan) {
                let held = OnlyWordsFilter.strip(CueMarkers.strip(cut.joined(separator: " ")))
                // A walk that already ended with no steps leaves the cut to be said now.
                if let late = PresentationSkillRegistry.shared.holdWalkCutReply(held, walking: walk,
                                                                                turn: requestFrame.operationID) {
                    tail += (tail.isEmpty ? "" : " ") + late
                    result.text += " " + late
                }
                trace("reply guard op=\(requestFrame.operationID) held cut for walk=\(walk) chars=\(held.count)")
            }
        } else if !agentClaims.isEmpty {
            result.text = OnlyWordsFilter.strip(CueMarkers.strip(shaped?.guardedText ?? ""))
        }
        if !tail.isEmpty {
            await gate.text(tail, push: push)
            await gate.textBlockEnded(push: push)
        }
        var spoken = OnlyWordsFilter.strip(CueMarkers.strip(shaped?.stream.spoken ?? ""))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if asksWhichPage {
            trace("browser tab: no url, asked op=\(ctx.operationID)")
            let asked = Decide.Line.whichPage
            await gate.line(asked, push: push)
            let said = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            result.text = said.isEmpty ? asked : said + " " + asked
            spoken = spoken.isEmpty ? asked : spoken + " " + asked
        }
        if shaped?.speech.saidAgentClaimFallback == true {
            // The claim stage put its line in `tail`, so on the server path it is not spoken twice.
            trace("reply guard op=\(requestFrame.operationID) whole reply was an agent claim; Canvas says its line")
            result.text = Self.noAgentSentLine
            spoken = Self.noAgentSentLine
        }
        // Nothing spoken is a silent turn, even when the filter dropped what the model wrote.
        if !recordOwnedOpening, spoken.isEmpty {
            trace("empty reply op=\(requestFrame.operationID) written_chars=\(result.text.count); asking the voice again")
            retriedForAnswer = true
            switch await retryForSpokenAnswer(requestFrame, context: ctx.context, push: push,
                                              triedTool: result.toolName != nil) {
            case .cancelled:
                late?.cancel()
                return nil
            case let .spoken(text):
                result.text = OnlyWordsFilter.strip(text)
                await push(LLMTextFrame(delta: result.text))
                await push(LLMTextBlockEndFrame())
            case .stillNothing:
                result.text = Self.emptyAnswerFailure
                await push(LLMTextFrame(delta: Self.emptyAnswerFailure))
                await push(LLMTextBlockEndFrame())
            }
        }
        let written = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let reply = written.isEmpty ? spoken : written
        if Self.sendsReceiptWithVoice(plan) {
            let heard = (spoken.isEmpty ? reply : spoken).trimmingCharacters(in: .whitespacesAndNewlines)
            let saidIt = !heard.isEmpty && result.text != Self.emptyAnswerFailure
            if saidIt { HandOffLine.voiceSaidReceipt(requestFrame.operationID) }
            trace("refine receipt op=\(requestFrame.operationID) said_by_reply=\(saidIt ? "yes" : "no")")
        }

        var inForce = shaped?.factsInForce ?? plan
        var said = result.text
        var pending: Task<Decide.TurnPlan, Never>?
        func shown() -> Set<String> {
            announced.union(shaped?.presentations.filter(\.presented).map(\.id) ?? [])
        }
        if late != nil, shaped?.factsInForce != nil {
            trace("late final plan not applied: the explain facts plan holds it op=\(operationID)")
            shaped?.finalPending = false
        } else if let late {
            switch await Deadline.race(lateWait, { await late.value }) {
            case let .value(final):
                guard !Task.isCancelled, shaped?.operationID == operationID else { return nil }
                await traceLatePath(ctx, "merged after audio")
                let (revision, replaced) = Self.finalRevision(current: inForce, final: final, shown: shown(),
                                                              announced: announced)
                withdrawStarted(replaced, ctx)
                // A late final plan is appended; the question-back rule does not drop its pieces.
                inForce = await apply(revision, to: inForce, ctx, gate: gate, push: push)
            case .failed, .timedOut:
                trace("final plan not back within \(lateWait); the reply ends on the plan in force "
                      + "op=\(operationID)")
                pending = late
            }
            shaped?.finalPending = false
        }
        guard !Task.isCancelled, interruptions == epoch, shaped?.operationID == operationID else {
            trace("reply end dropped: a barge-in came during the final-plan wait op=\(operationID)")
            late?.cancel()
            return nil
        }
        if let recalledContext, let router {
            factsWatch?.cancel()
            let recallPlan = await afterRecallPlan(router: router, current: inForce, ctx, context: recalledContext,
                                                   facts: facts)
            guard !Task.isCancelled, shaped?.operationID == operationID else { return nil }
            if let recallPlan {
                let revision = Self.keepingAnnounced(
                    Decide.revise(pause: inForce, final: recallPlan, shown: shown(), pauseRan: true),
                    announced: announced, current: inForce)
                inForce = await apply(afterQuestionBack(revision, reply: reply, current: inForce, ctx),
                                      to: inForce, ctx, gate: gate, push: push)
            }
        }

        // A piece still to be shown waits as long as the explain-facts call may run.
        if let facts, shaped?.factsSettled == false {
            let waits = shaped?.presentations.contains { !$0.presented } == true
            switch await Deadline.race(waits ? Self.explainFactsWait : lateWait, { await facts.task.value }) {
            case let .value(outcome):
                guard !Task.isCancelled, shaped?.operationID == operationID else { return nil }
                inForce = await factsLanded(outcome, start: inForce, ctx, gate: gate, push: push, speaking: false)
                    ?? inForce
            case .failed, .timedOut:
                shaped?.factsSettled = true
                shaped?.factsPending = false
                traceFactsWait(operationID)
                trace("[canvas] explain facts op=\(operationID) ms=pending gate=pending applied=none")
            }
        }

        if !lookups.isEmpty {
            await runWorkActions(lookups, plan: plan, ctx, gate: gate, push: push, announces: false)
        }

        // A recited list never makes an island; the view moves to a place already holding it.
        let items = shaped?.stream.islandItems
        if let items {
            switch Decide.listPlace(items: items, plan: inForce, turn: ctx.turn, board: ctx.board,
                                    t: ctx.thresholds) {
            case let .show(address):
                trace("recited list of \(items.count) items: shown at \(address.traceName) op=\(operationID)")
                if !inForce.actions.contains(.show(address)) {
                    var shownList = inForce
                    shownList.version = inForce.version + 1
                    shownList.actions = inForce.actions + [.show(address)]
                    let revision = Decide.revise(pause: inForce, final: shownList, shown: shown(), pauseRan: true)
                    inForce = await apply(revision, to: inForce, ctx, gate: gate, push: push)
                }
            case .inPlan:
                trace("recited list of \(items.count) items: in this turn's piece op=\(operationID)")
            case .nowhere where inForce.loopSpeaks:
                // A loop turn's list is never cut to "There are N of them"; a long one with no drawing goes on the whiteboard as a flow.
                var place: String?
                if items.count > Self.listSpokenLimit,
                   let listed = loopListDrawing?(items, inForce, ctx.turn, ctx.board, ctx.thresholds, channels) {
                    var revision = Decide.revise(pause: inForce, final: listed, shown: shown(), pauseRan: true)
                    revision.followUp = nil
                    inForce = await apply(revision, to: inForce, ctx, gate: gate, push: push)
                    place = "whiteboard"
                }
                let completion = Self.loopListCompletion(items, place: place)
                await gate.line(completion, push: push)
                let said = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                result.text = said.isEmpty ? completion : said + " " + completion
                trace("recited list of \(items.count) items: loop turn place=\(place ?? "none") op=\(operationID)")
            case .nowhere:
                // With no place to show the items, the voice finishes its own sentence instead of a dangling lead-in.
                let completion = Self.listCompletion(items)
                await gate.line(completion, push: push)
                let said = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                result.text = said.isEmpty ? completion : said + " " + completion
                trace("recited list of \(items.count) items: on no place; finished in speech"
                      + " mode=\(items.count <= Self.listSpokenLimit ? "items" : "standalone") op=\(operationID)")
            }
        }

        // A drawing not yet requested waits for the final plan, which may still withdraw it.
        var deferred: [Presentation] = []
        let ended = shaped
        if let turn = shaped, turn.operationID == operationID {
            for index in turn.presentations.indices where !turn.presentations[index].presented {
                if let reserved = turn.presentations[index].reserved, turn.withdrawnDraws.contains(reserved) {
                    continue
                }
                shaped?.presentations[index].presented = true
                let piece = turn.presentations[index]
                // A pending picture waits for the example form, which decides its surface; a section island waits too.
                if shaped?.picturePending == true, piece.place != .island || piece.holdsSections {
                    var waiting = pendingPictures[operationID]
                        ?? PendingPicture(turn: turn, pieces: [], gist: spoken, reply: reply)
                    waiting.pieces.append(piece)
                    pendingPictures[operationID] = waiting
                    trace("picture waits for the example form after the reply op=\(operationID)")
                    continue
                }
                if pending != nil, piece.place != .island {
                    deferred.append(piece)
                    continue
                }
                // The holding line is not an answer, so no island is written from it.
                if holding, piece.place == .island {
                    await present(piece, of: turn, gist: "", reply: "", push: push)
                    continue
                }
                let gist = piece.place == .island && items != nil
                    ? ([spoken] + (items ?? []).map { "- " + CueMarkers.strip($0) }).joined(separator: "\n")
                    : spoken
                await present(piece, of: turn, gist: gist, reply: reply, push: push)
            }
        }

        for case let .line(text) in inForce.pieces.map(\.content) where !plan.pieces.contains(where: { $0.content == .line(text) }) {
            said += " " + text
        }
        let playback = offerPlayback(ctx.turn)
        note(settleOffer(after: inForce, turn: requestFrame.operationID, playback: playback), call: ctx.call)
        note(holdGuess(after: inForce, turn: requestFrame.operationID, heard: ctx.utterance, call: ctx.call,
                       playback: playback), call: ctx.call)
        if router != nil, !ctx.fileRefs.isEmpty {
            turnResults[ctx.call]?.fileScoring = VoiceTurnRoutingInput(
                utterance: ctx.utterance, messages: requestFrame.messages,
                availableContext: ctx.baseContext.prompt, runningBackgroundTasks: ctx.baseContext.inFlightText,
                filesInPlay: ctx.fileRefs, reply: result.text, operationID: requestFrame.operationID)
        }
        endTurn(ctx, said: said)
        await handBack(ctx.call)
        Trace.line(VoiceUsage.traceLine(result.usage))
        TurnTracing.record(requestFrame.operationID, "turn.tool", start: toolStarted, attributes: [
            "canvas.tool": .string(voiceTool),
            "canvas.plan.pieces": .strings(plan.pieces.map { Self.pieceKind($0.content) }),
            "canvas.reply.promised_work": .bool(promised),
            "canvas.reply.retried_for_answer": .bool(retriedForAnswer),
            "canvas.reply.agent_claims_removed": .int(agentClaims.count),
            "canvas.reply.sentences_cut": .int(shaped?.replyGuard.cut.count ?? 0),
        ])
        TraceEvents.text(role: "voice", said)
        if let usage = result.usage {
            ProductTurns.noteUsage(requestFrame.operationID, prompt: usage.promptTokens,
                                   completion: usage.completionTokens, cached: usage.cachedTokens)
        }
        await push(LLMResponseEndFrame(stopReason: result.stopReason))
        if let pending, !Task.isCancelled, shaped?.operationID == operationID {
            // Fail unshown pieces before `shaped` goes, so a late revision presents in a reply of its own.
            for piece in shaped?.presentations ?? [] where !piece.presented { piece.visual?.fail("not presented") }
            shaped = nil
            if let ended, !deferred.isEmpty {
                presentDeferred(deferred, of: ended, gist: spoken, reply: reply, late: pending, current: inForce, ctx,
                                push: push)
            }
            awaitLateRevision(pending, current: inForce, ctx, push: push)
        } else {
            for piece in deferred { piece.visual?.fail("not presented") }
        }
        return nil
    }

    private func traceLatePath(_ ctx: TurnContext, _ path: String) async {
        guard ctx.lateKeepsPause, let whole = ctx.lateWhole, await whole.value != nil else { return }
        trace("late final plan path: \(path) op=\(ctx.operationID)")
    }

    private func presentDeferred(_ pieces: [Presentation], of turn: ShapedTurn, gist: String, reply: String,
                                 late: Task<Decide.TurnPlan, Never>, current: Decide.TurnPlan, _ ctx: TurnContext,
                                 push: Push) {
        let wait = lateMaxAge
        trace("drawing waits for the final plan, at most \(wait) op=\(ctx.operationID)")
        Task { [weak self] in
            var withdrawn: Set<Address> = []
            switch await Deadline.race(wait, { await late.value }) {
            case let .value(final):
                let islands = Set(current.pieces.filter { if case .island = $0.content { true } else { false } }
                    .map(\.id))
                let revision = Decide.revise(pause: current, final: final, shown: islands, pauseRan: true)
                for case let .draw(address) in revision.withdrawn { withdrawn.insert(address) }
            case .failed, .timedOut:
                break
            }
            await self?.presentDeferred(pieces, of: turn, gist: gist, reply: reply, withdrawn: withdrawn, push: push)
        }
    }

    private func presentDeferred(_ pieces: [Presentation], of turn: ShapedTurn, gist: String, reply: String,
                                 withdrawn: Set<Address>, push: Push) async {
        for piece in pieces {
            if let reserved = piece.reserved, withdrawn.contains(reserved) {
                trace("final plan withdrew the drawing at \(reserved.traceName); not requested op=\(turn.operationID)")
                piece.visual?.fail("withdrawn")
                if piece.way.map({ Decide.ExplainWay.mains.contains($0) }) == true, exampleOp == turn.operationID {
                    ExampleWriterTasks.shared.cancel(turn.operationID, reason: "withdrawn")
                    exampleOp = nil
                }
                continue
            }
            await present(piece, of: turn, gist: gist, reply: reply, push: push)
        }
    }

    private func apply(_ revision: Decide.Revision, to current: Decide.TurnPlan, _ ctx: TurnContext,
                       gate: ResponseReleaseGate, push: Push, explainAdded: Bool = false) async -> Decide.TurnPlan {
        // A later plan heard more: its presentation answers go to the island's author even when nothing else changed.
        if shaped?.operationID == ctx.operationID, let presentation = revision.plan.presentation {
            shaped?.presentation = presentation
        }
        if shaped?.operationID == ctx.operationID, let explanation = revision.plan.explanation {
            shaped?.explanation = explanation
        }
        // A new agent-run step is applied even when nothing else changed; a sent brief is applied where it is sent.
        if let step = revision.plan.agentRun, step != current.agentRun, !step.isDispatched {
            await staging.applyAgentRun(revision.plan, turn: ctx.operationID)
        }
        if let step = revision.plan.brainstorm, step != current.brainstorm {
            await staging.applyBrainstorm(revision.plan, turn: ctx.operationID)
        }
        if let step = revision.plan.decision, step != current.decision {
            await staging.applyDecision(revision.plan, turn: ctx.operationID)
        }
        guard !revision.isNone else {
            trace("plan revision: none op=\(ctx.operationID)")
            return current
        }
        var revision = revision
        // Once a picture piece is presented the owner is locked; a pending picture holds the whiteboard plan until the example form decides.
        if shaped?.operationID == ctx.operationID,
           let owner = shaped?.pictureOwner ?? (shaped?.picturePending == true ? "whiteboard" : nil) {
            let other = owner == "whiteboard" ? "island" : "whiteboard"
            let byPack = shaped?.pictureOwnedByPack == true
            let wanted = revision.added.filter { Self.pictureKind($0) == other }
            if !wanted.isEmpty {
                revision.added.removeAll { Self.pictureKind($0) == other }
                revision.plan.pieces.removeAll { piece in wanted.contains { $0.id == piece.id } }
                func otherKind(_ action: Decide.Action) -> Bool {
                    switch action {
                    case .draw: other == "whiteboard"
                    case .openIsland: other == "island"
                    default: false
                    }
                }
                revision.plan.actions.removeAll(where: otherKind)
                revision.actions.removeAll(where: otherKind)
            }
            let presentedReserved = Set(shaped?.presentations.filter(\.presented).compactMap(\.reserved) ?? [])
            // A pack-decided picture is kept: the later plan was made on fewer or other answers.
            let kept = revision.withdrawn.filter { action in
                switch action {
                case let .draw(address): byPack ? owner == "whiteboard" : presentedReserved.contains(address)
                case let .openIsland(address): byPack ? owner == "island" : presentedReserved.contains(address)
                default: false
                }
            }
            if !kept.isEmpty {
                revision.withdrawn.removeAll { action in kept.contains(action) }
            }
            var keptDropped: [String] = []
            if byPack {
                let ownerPrefixes = owner == "whiteboard" ? ["drawing:", "steps:"] : ["island:"]
                keptDropped = revision.dropped.filter { id in ownerPrefixes.contains { id.hasPrefix($0) } }
                revision.dropped.removeAll { keptDropped.contains($0) }
                for piece in current.pieces where Self.pictureKind(piece) == owner
                    && !revision.plan.pieces.contains(where: { $0.id == piece.id }) {
                    revision.plan.pieces.append(piece)
                }
                for action in current.actions where kept.contains(action) && !revision.plan.actions.contains(action) {
                    revision.plan.actions.append(action)
                }
                if owner == "whiteboard", let walk = revision.walkWithdrawn {
                    revision.walkWithdrawn = nil
                    revision.plan.walk = current.walk ?? walk
                }
                if !wanted.isEmpty || !kept.isEmpty || !keptDropped.isEmpty {
                    revision.plan.explanation = current.explanation
                    revision.plan.packWalk = current.packWalk
                    revision.plan.redrawOf = current.redrawOf
                    shaped?.explanation = current.explanation
                }
            }
            if !wanted.isEmpty || !kept.isEmpty || !keptDropped.isEmpty {
                trace("picture owner revision ignored wanted=\(other) owner=\(owner)"
                      + " decided_by=\(byPack ? "pack" : "first_shown")"
                      + " pieces=\(wanted.map(\.id).joined(separator: ","))"
                      + " kept_withdrawn=\(kept.map(\.traceName).joined(separator: ","))"
                      + " kept_dropped=\(keptDropped.joined(separator: ",")) op=\(ctx.operationID)")
            }
            if revision.isNone {
                trace("plan revision: none op=\(ctx.operationID) reason=picture owner locked")
                return current
            }
        }
        if let last = lastVersion, last.turn == ctx.operationID, revision.plan.version <= last.version {
            revision.plan.version = last.version + 1
        }
        await record(revision.plan, ctx, push: push)
        if let line = revision.plan.coverageDecision, line != current.coverageDecision {
            trace("[canvas] coverage gate op=\(ctx.operationID) " + line)
        }
        if let line = revision.plan.explainDecision, line != current.explainDecision {
            trace(line + " op=\(ctx.operationID)")
        }
        if revision.plan.combinedDecisions != current.combinedDecisions {
            for line in revision.plan.combinedDecisions { trace(line + " op=\(ctx.operationID)") }
        }
        trace("plan revision op=\(ctx.operationID) added=\(revision.added.map(\.id)) dropped=\(revision.dropped) "
              + "withdrawn=\(revision.withdrawn.map(\.traceName)) actions=\(revision.actions.map(\.traceName)) "
              + "follow_up=\(revision.followUp != nil)")
        let mine = shaped?.operationID == ctx.operationID
        for case let .draw(address) in revision.withdrawn
        where shaped?.presentations.contains(where: { $0.presented && $0.reserved == address }) == true {
            trace("withdrawn drawing at \(address.traceName) was already requested op=\(ctx.operationID)")
        }
        if mine {
            shaped?.presentations.removeAll { piece in
                guard !piece.presented else { return false }
                if revision.dropped.contains(piece.id) { return true }
                return revision.withdrawn.contains { action in
                    switch action {
                    case let .amend(address): piece.target == address
                    case let .openIsland(address), let .draw(address):
                        revision.plan.pieces.first { $0.id == piece.id }?.reserved == address
                            || current.pieces.first { $0.id == piece.id }?.reserved == address
                    default: false
                    }
                }
            }
        }
        var added = Self.presentations(of: revision.plan, pieces: revision.added)
        if explainAdded {
            for index in added.indices where added[index].place != .island { added[index].addedByExplain = true }
        }
        if let walk = revision.walkWithdrawn { await staging.withdraw(walk: walk) }
        // Staging runs at most one guide tour answer per turn.
        let moves = revision.actions.filter {
            switch $0 {
            case .show, .move, .stopSpeaking, .guide, .answerAgent: true
            default: false
            }
        }
        if !moves.isEmpty || revision.walkAdded != nil {
            var delta = revision.plan
            delta.actions = moves
            delta.walk = revision.walkAdded
            let ran = await stage(delta, turn: ctx.operationID)
            for case let .guide(answer) in moves {
            await reportActed(ran, push: push)
                trace("guide action from late plan op=\(ctx.operationID) answer=\(Decide.Action.guide(answer).traceName) "
                      + "ran=\(ran.contains(.guide(answer)))")
            }
        }
        guard await waitForRest(revision.plan, ctx) else { return revision.plan }
        if let line = revision.plan.briefDecision, line != current.briefDecision {
            trace(line + " op=\(ctx.operationID)")
        }
        let notice = await runWorkActions(revision.actions, plan: revision.plan, ctx, gate: gate, push: push)
        if let notice { lastAppliedLine = notice }
        let sends = revision.actions.contains { if case .send = $0 { true } else { false } }
        // The follow-up line plays at once.
        if let followUp = revision.followUp, notice == nil, !sends,
           let line = followUp.line ?? added.first.map({ $0.place == .island ? Self.lateIslandLine : Self.lateDrawingLine }) {
            await gate.line(line, push: push)
            lastAppliedLine = line
        }
        if mine {
            shaped?.presentations += added
        } else {
            for piece in added {
                var turn = ShapedTurn(presentations: [], question: ctx.turn.text, operationID: ctx.operationID,
                                      conversation: ctx.request.messages, voiceContext: ctx.context, cues: nil,
                                      reads: reads(ctx.turn))
                turn.epoch = interruptions
                turn.presentation = revision.plan.presentation
                turn.explanation = revision.plan.explanation
                await present(piece, of: turn, gist: "", reply: "", push: push)
            }
        }
        return revision.plan
    }

    /// A recall never authorizes work by itself.
    private func afterRecallPlan(router: any VoiceTurnRouting, current: Decide.TurnPlan, _ ctx: TurnContext,
                                 context: VoiceContext.Assembled, facts: ExplainFactsWait?) async -> Decide.TurnPlan? {
        var input = TurnHandoff.turnRoutingInput(utterance: ctx.utterance, messages: ctx.request.messages,
                                          context: context, pendingOffer: TurnHandoff.routerOffer(ctx.board.pendingOffer),
                                          operationID: ctx.operationID, afterRecall: true)
        input.board = ctx.board
        input.browsesWeb = ctx.thresholds.browsesWebByVoice
        let asked = input
        switch await Deadline.race(Self.afterRecallBudget, { try await router.jevAnswers(.final, asked) }) {
        case var .value(answers?):
            // The recall pass does not ask `needs_board_memory`; reuse the turn's early answer.
            if answers.needsBoardMemory == nil { answers.needsBoardMemory = ctx.earlyBoardMemory }
            // Merge explain facts already in, so this plan keeps their islands and drawings.
            if let explained = await facts?.landed()?.facts {
                answers = answers.addingExplainFacts(explained)
            }
            return planner(.turn(ctx.turn, answers, moment: .recall, previous: current), ctx.board,
                           ctx.thresholds, channels)
        case .value(nil):
            return nil
        case let .failed(error):
            trace("post-recall router failed; no change — \(error.localizedDescription)")
            return nil
        case .timedOut:
            trace("post-recall router exceeded \(Self.afterRecallBudget); no change")
            return nil
        }
    }

    // MARK: - Passages for the island's author

    final class PassageScores: @unchecked Sendable {
        private let lock = NSLock()
        private var value: [String: Double]?

        func set(_ scores: [String: Double]) {
            lock.lock()
            value = scores
            lock.unlock()
        }

        var current: [String: Double]? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    struct PassageScoring: Sendable {
        let asked: [BoardPassage]
        let recalled: [BoardPassage]
        let cut: Double
        let scores: PassageScores?
    }

    /// Bounded by the router's own timeout; nothing waits on it.
    private func startPassageScoring(_ ctx: TurnContext, messages: [ConversationMessage], operationID: UUID) {
        let asked = Array(ctx.passages
            .sorted { $0.score > $1.score }
            .reduce(into: [BoardPassage]()) { kept, passage in
                if !kept.contains(where: { $0.chunk.id == passage.chunk.id }) { kept.append(passage) }
            }
            .prefix(VoiceTurnRoutingInput.passageLimit))
        shaped?.passagesAsked = asked
        guard let router, !asked.isEmpty else { return }
        var input = TurnHandoff.turnRoutingInput(utterance: ctx.utterance, messages: messages,
                                                 context: ctx.context, pendingOffer: nil, operationID: operationID)
        input.board = ctx.board
        input.passages = asked.enumerated().map { index, passage in
            VoiceTurnRoutingInput.Passage(id: String(index), source: Self.source(of: passage),
                                          title: passage.chunk.title, text: passage.text)
        }
        let scores = PassageScores()
        shaped?.passageScores = scores
        let trace = self.trace
        shaped?.passageCall = Task {
            do {
                scores.set(try await router.routePassages(input))
            } catch {
                trace("author passages: jev failed — \(error.localizedDescription)")
            }
        }
    }

    private func passageScoring(_ turn: ShapedTurn) -> PassageScoring? {
        var seen = Set<Int64>()
        let recalled = turn.recallPassages.filter { seen.insert($0.chunk.id).inserted }
        guard !turn.passagesAsked.isEmpty || !recalled.isEmpty else { return nil }
        return PassageScoring(asked: turn.passagesAsked, recalled: recalled, cut: turn.passageCut,
                              scores: turn.passageScores)
    }

    /// Scores not back yet give the recalled passages alone; authoring never waits.
    static func authorPassages(_ scoring: PassageScoring, trace: @Sendable (String) -> Void) -> [AuthorPassage] {
        let ready = scoring.scores?.current
        if !scoring.asked.isEmpty, scoring.scores != nil, ready == nil {
            trace("author passages: scores not ready")
        }
        let scores = ready ?? [:]
        let recalledIDs = Set(scoring.recalled.map(\.chunk.id))
        let needed = scoring.asked.enumerated().filter { index, passage in
            (scores[String(index)] ?? 0) >= scoring.cut && !recalledIDs.contains(passage.chunk.id)
        }.map(\.element)
        trace("[canvas island-plan] author passages sent=\(needed.count + scoring.recalled.count)"
              + " of \(scoring.asked.count + scoring.recalled.count) cut=\(scoring.cut)"
              + " recall=\(scoring.recalled.count)"
              + (scoring.asked.isEmpty ? "" : " scores=" + scoring.asked.indices.map { index in
                  scores[String(index)].map { String(format: "%.2f", $0) } ?? "unanswered"
              }.joined(separator: ",")))
        return (needed + scoring.recalled).map { passage in
            AuthorPassage(source: source(of: passage), title: passage.chunk.title,
                          text: passage.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func source(of passage: BoardPassage) -> String {
        passage.chunk.locator.isEmpty
            ? passage.chunk.provenance
            : "\(passage.chunk.provenance) (\(passage.chunk.locator))"
    }

    // MARK: - Recall

    static let unrankedRecallHeader = "These results were not sorted by relevance: the ranking step did not "
        + "finish in time, so some of the files may be about something else. Use a file only if it is about the "
        + "exact thing asked (the same name, number or path); if none is, say you do not have that information."

    static func recallResult(query: String, found: Bool, unranked: Bool) -> String {
        let nudge = recallNudge(query: query, found: found)
        return found && unranked ? unrankedRecallHeader + " " + nudge : nudge
    }

    static func recallNudge(query: String, found: Bool) -> String {
        found
            ? "Recall found what the board's knowledge base holds on \"\(query)\": the files it came from are now in the FILES IN PLAY section of your context. Answer only what those files support, say briefly what is still uncertain, and do not claim that more work has started or offer an agent yourself. Do not repeat what you already said."
            : "Recall found nothing in the board's knowledge base for \"\(query)\". Say what can be answered from the conversation, state the missing detail briefly, and do not claim that more work has started or offer an agent yourself."
    }

    /// Recall, then a second tool-less request with what came back; returns that request's context for the pass after it.
    private func answerFromRecall(
        _ requestFrame: LLMRequestFrame, call: UUID, first: StreamResult, baseContext: VoiceContext.Assembled,
        push: Push, responseGate: ResponseReleaseGate, turnPlan: String
    ) async -> (outcome: StreamOutcome, context: VoiceContext.Assembled) {
        let query = (Self.decode(toolJSON: first.toolJSON ?? "")[VoiceTool.queryKey] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let said = first.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        var passages: [BoardPassage] = []
        if let retriever, !query.isEmpty {
            // Its own task so it can outlive its budget into the late window.
            let search = Task { try await retriever.recall(query: query) }
            defer { search.cancel() }
            switch await Deadline.race(recallBudget, { try await search.value }) {
            case let .value(found):
                passages = found
            case let .failed(error):
                trace("recall failed; answering without it — \(error.localizedDescription)")
            case .timedOut:
                trace("recall exceeded its \(recallBudget) budget; waiting for late local retrieval")
                switch await Deadline.race(recallLateWindow, { try await search.value }) {
                case let .value(found): passages = found
                case .failed, .timedOut: trace("late recall found no usable evidence")
                }
            }
        }
        trace("recall \"\(query)\" \(passages.count) passage(s)" + (passages.anyUnranked ? " unranked" : ""))
        var found: [BoardFile] = []
        if let retriever, !passages.isEmpty { found = await retriever.files(for: passages) }
        let recalled = baseContext.addingBoardFiles(await turnQueries[call]?.recalledFiles(found) ?? [])
        guard !Task.isCancelled else { return (.cancelled, recalled) }
        shaped?.voiceContext = recalled
        shaped?.recallPassages += passages
        var messages = requestFrame.messages
        if !said.isEmpty { messages.append(ConversationMessage(role: .assistant, text: said)) }
        // Recalled passages live only in this request.
        messages.append(ConversationMessage(role: .user, text: Self.recallResult(query: query, found: !passages.isEmpty,
                                                                                     unranked: passages.anyUnranked)))
        let request: HTTPRequest
        do {
            request = try VoiceRequest.build(credential: credential, context: Self.adding(turnPlan, to: recalled),
                                             messages: messages, model: model, streaming: true, tools: [])
        } catch {
            return (.failed("Could not build the recall request: \(error.localizedDescription)"), recalled)
        }
        // This pass speaks into the first pass's `ShapedSpeech`, which a fresh server filter would not have.
        switch await consume(request, push: push, speaking: true, responseGate: responseGate,
                             onServer: false, operationID: requestFrame.operationID, pass: "recall") {
        case .cancelled:
            return (.cancelled, recalled)
        case let .failed(reason):
            return (.failed(reason), recalled)
        case let .done(second):
            var answered = second
            answered.text = said.isEmpty ? second.text : said + " " + second.text
            answered.wroteToolMarkup = first.wroteToolMarkup || second.wroteToolMarkup
            return (.done(answered), recalled)
        }
    }

    // MARK: - One source answer for speech and the island

    /// A failed or cancelled write releases the section waiter with no answer.
    private func speakSourceAnswer(_ answer: Decide.TurnPlan.SourceAnswer, record: SourceRecord,
                                   gate: ResponseReleaseGate, push: Push,
                                   operationID: String) async -> StreamResult? {
        SourceAnswerStore.shared.begin(key: answer.key, question: answer.question, recordID: record.id)
        let trace = self.trace
        let ledgerOp = UUID(uuidString: operationID)
        let strict = SourceAnswerChecks.strict
        TurnLedger.mark(ledgerOp, "source_answer", .queued, fields: ["checks": strict ? "strict" : "off"])
        let written = await SourceAnswerDelivery.run {
            await TurnLedger.$scope.withValue(ledgerOp.map { TurnLedger.Scope(op: $0, part: "source_answer") }) {
                await TurnLedger.$contextChars.withValue(answer.passages.count) {
                    if strict {
                        return await SourceAnswerText.write(
                            question: answer.question, passages: answer.passages, hits: answer.hits, record: record,
                            verdict: answer.verdict, applies: answer.applies, short: answer.endsOnQuestion != nil,
                            trace: trace)
                    }
                    return await SourceAnswerText.writeUnchecked(
                        question: answer.question, passages: answer.passages, hits: answer.hits, record: record,
                        verdict: answer.verdict, applies: answer.applies, short: answer.endsOnQuestion != nil,
                        trace: trace)
                }
            }
        }
        // The deadline does not rely on the provider honouring cancellation; a late reply publishes nothing.
        guard !Task.isCancelled, let written else {
            SourceAnswerStore.shared.set(nil, key: answer.key, question: answer.question, recordID: record.id)
            TurnLedger.mark(ledgerOp, "source_answer", Task.isCancelled ? .cancelled : .failed,
                            reason: Task.isCancelled ? "cancelled" : "no_text_voice_answers")
            trace("source answer written model=none ms=0 op=\(operationID) reason=no text; no island section")
            return nil
        }
        SourceAnswerStore.shared.set(written, key: answer.key, question: answer.question, recordID: record.id)
        TurnLedger.mark(ledgerOp, "source_answer", .done, fields: ["checks": written.checks.rawValue])
        trace("source answer written model=\(written.model) ms=\(written.ms) checks=\(written.checks.rawValue)"
              + " op=\(operationID) labels=\(written.labels.joined(separator: ",")) steps=\(written.steps.count) spoken=yes")
        SourceLayerLedger.shared.mark(answer.hits.map(\.unit.id), record: record.id)
        if let layer = answer.layer {
            trace("source layer added op=\(operationID) layer=\(layer) units=\(answer.hits.map(\.unit.label).joined(separator: ","))")
        }
        var speakable = written.speakable(record: record)
        if let question = answer.endsOnQuestion {
            speakable += " " + question
            trace("ask draw question spoken after source answer op=\(operationID)")
        }
        await gate.line(speakable, push: push)
        return StreamResult(text: speakable, spokenText: speakable)
    }

    // MARK: - One stream, read to its end

    private struct StreamResult {
        var toolName: String?
        var toolJSON: String?
        var stopReason: String?
        var text = ""
        var wroteToolMarkup = false
        /// Only chat completions with `stream_options.include_usage` send token counts.
        var usage: VoiceUsage?
        var firstTextAt: Date?
        /// What the person heard of this stream.
        var spokenText = ""
    }

    static func pieceKind(_ content: Any) -> String {
        let described = String(describing: content)
        return String(described.prefix { $0 != "(" })
    }

    private enum StreamOutcome {
        case done(StreamResult)
        /// Push nothing further: the pre-interruption epoch is refused downstream anyway.
        case cancelled
        case failed(String)
    }


    private enum SpokenAnswerRetryOutcome {
        case spoken(String)
        case stillNothing
        case cancelled
    }

    /// One retry, with no tools, for an unoffered background tool call and no words.
    private func retryForSpokenAnswer(
        _ requestFrame: LLMRequestFrame,
        context assembledContext: VoiceContext.Assembled,
        push: Push,
        triedTool: Bool = true
    ) async -> SpokenAnswerRetryOutcome {
        guard !Task.isCancelled else { return .cancelled }
        let nudged = requestFrame.messages + [ConversationMessage(
            role: .user,
            text: (triedTool ? "Your previous reply attempted a tool Bicycle did not offer." : "Your previous reply said nothing the person could hear.")
                + " Answer the user's question directly in one to three spoken sentences. Do not call a tool."
        )]
        let request: HTTPRequest
        do {
            request = try VoiceRequest.build(
                credential: credential,
                context: assembledContext,
                messages: nudged,
                model: model,
                streaming: true,
                tools: []
            )
        } catch {
            return .stillNothing
        }

        switch await consume(request, push: push, speaking: false, operationID: requestFrame.operationID,
                             pass: "retry") {
        case .cancelled:
            return .cancelled
        case .failed:
            return .stillNothing
        case let .done(reply):
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .stillNothing : .spoken(text)
        }
    }


    private static let emptyAnswerFailure =
        "I couldn't produce a usable answer for that. Please ask again."

    /// `speaking` is false on the retry: the first reply is already playing, so a second would be spoken over it.
    private func consume(
        _ request: HTTPRequest,
        push: Push,
        speaking: Bool,
        responseGate: ResponseReleaseGate? = nil,
        canRecall: Bool = false,
        onServer: Bool = true,
        start: ReplyStart? = nil,
        operationID: UUID? = nil,
        pass: String = "reply"
    ) async -> StreamOutcome {
        let turn = operationID ?? TurnTracing.current
        let key = "turn.voice_llm.\(pass)"
        let began = Date()
        let ledgerPart = pass == "reply" ? "voice_reply" : "voice_\(pass)"
        TurnLedger.mark(turn, ledgerPart, .started, fields: ["model": model, "on_server": onServer ? "yes" : "no"])
        // Only the first voice reply feeds the example writer's scene.
        let feed = pass == "reply" || pass == "gist" ? sceneFeed : nil
        let outcome = await TurnLedger.$scope.withValue(turn.map { TurnLedger.Scope(op: $0, part: ledgerPart) }) {
            await TurnTracing.$active.withValue(turn.map { TurnTracing.context($0, key: key) }) {
                await consumeStream(request, push: push, speaking: speaking, responseGate: responseGate,
                                    canRecall: canRecall, onServer: onServer, start: start, sceneFeed: feed)
            }
        }
        if let feed {
            switch outcome {
            case .done: feed.finish()
            case .cancelled: feed.finish(failure: "cancelled")
            case let .failed(reason): feed.finish(failure: "failed:" + String(reason.prefix(40)).replacingOccurrences(of: " ", with: "_"))
            }
            if sceneFeed === feed { sceneFeed = nil }
        }
        switch outcome {
        case .cancelled: TurnLedger.mark(turn, ledgerPart, .cancelled, reason: "cancelled")
        case let .failed(reason): TurnLedger.mark(turn, ledgerPart, .failed, reason: reason)
        case let .done(result):
            if let first = result.firstTextAt {
                TurnLedger.mark(turn, ledgerPart, .firstOutput, at: first)
            }
            TurnLedger.mark(turn, ledgerPart, .done, fields: [
                "ttft_ms": result.firstTextAt.map { String(Int($0.timeIntervalSince(began) * 1_000)) } ?? "-",
                "output_chars": String(result.text.count),
            ])
        }
        guard let turn else { return outcome }
        var attributes: [String: ProductEventValue] = [
            "canvas.voice.pass": .string(pass),
            "canvas.voice.route": .string(credential.kind.rawValue),
            "gen_ai.request.model": .string(model),
            "canvas.voice.on_server": .bool(onServer),
        ]
        var error: String?
        switch outcome {
        case .cancelled:
            attributes["canvas.voice.outcome"] = .string("cancelled")
        case let .failed(reason):
            attributes["canvas.voice.outcome"] = .string("failed")
            error = reason
        case let .done(result):
            attributes["canvas.voice.outcome"] = .string("done")
            if let first = result.firstTextAt {
                attributes["canvas.voice.ttft_ms"] = .int(Int(first.timeIntervalSince(began) * 1_000))
            }
            if let usage = result.usage {
                if let value = usage.promptTokens { attributes["gen_ai.usage.input_tokens"] = .int(value) }
                if let value = usage.completionTokens { attributes["gen_ai.usage.output_tokens"] = .int(value) }
                if let value = usage.cachedTokens { attributes["canvas.voice.cached_tokens"] = .int(value) }
            }
            if let tool = result.toolName { attributes["canvas.voice.tool"] = .string(tool) }
            if let stop = result.stopReason { attributes["canvas.voice.stop_reason"] = .string(stop) }
            if TurnTracing.sharesText { attributes["canvas.reply"] = .string(String(result.text.prefix(4000))) }
        }
        TurnTracing.record(turn, "turn.voice_llm", key: key, start: began, attributes: attributes, error: error)
        return outcome
    }

    private func consumeStream(
        _ request: HTTPRequest,
        push: Push,
        speaking: Bool,
        responseGate: ResponseReleaseGate? = nil,
        canRecall: Bool = false,
        onServer: Bool = true,
        start: ReplyStart? = nil,
        sceneFeed: ExampleSceneFeed? = nil
    ) async -> StreamOutcome {
        // Passed in and out rather than captured, so no variable is shared across the gate's suspension.
        struct Speech {
            var result: StreamResult
            var filter: SpokenReplyFilter
        }
        var speech = Speech(result: StreamResult(),
                            filter: SpokenReplyFilter(speaking: speaking, canRecall: canRecall,
                                                      holdsUnspokenTail: holdsUnspokenTail))
        let trace = self.trace
        func speak(_ text: String, _ speech: inout Speech) async {
            guard !text.isEmpty else { return }
            speech.result.spokenText += text
            if let responseGate { await responseGate.text(text, push: push) }
            else { await push(LLMTextFrame(delta: text)) }
        }
        func perform(_ steps: [SpokenReplyFilter.Step], _ speech: inout Speech) async {
            for step in steps {
                switch step {
                case let .speak(text):
                    await speak(text, &speech)
                case .present:
                    await presentIfReady(push: push)
                case .blockEnded:
                    if let responseGate { await responseGate.textBlockEnded(push: push) }
                    else { await push(LLMTextBlockEndFrame()) }
                }
            }
        }
        func settle(_ speech: inout Speech) async {
            var turn = shaped?.speech
            let steps = speech.filter.settle(shaped: &turn)
            if let turn { shaped?.speech = turn }
            await perform(steps, &speech)
        }
        /// A recall drops what was not yet spoken.
        func toolNamed(_ name: String, _ speech: inout Speech) async {
            var turn = shaped?.speech
            let outcome = speech.filter.toolNamed(name, shaped: &turn)
            if let turn { shaped?.speech = turn }
            switch outcome {
            case .ignored:
                return
            case let .settled(steps):
                await perform(steps, &speech)
            case let .recall(held, ended):
                var dropped = held
                if let responseGate, await responseGate.discardPending() {
                    dropped = speech.result.spokenText + held
                    speech.result.spokenText = ""
                }
                if !dropped.isEmpty { trace("recall named; dropped unspoken text \"\(dropped)\"") }
                if ended {
                    var turn = shaped?.speech
                    let steps = speech.filter.blockEnd(shaped: &turn)
                    if let turn { shaped?.speech = turn }
                    await perform(steps, &speech)
                }
            }
        }
        do {
            let spoken = speaking && onServer ? SpokenReplyContext(config: spokenFilterConfig(canRecall: canRecall)) : nil
            let lines = ModelTrace.$route.withValue(ModelTrace.route ?? credential.kind.rawValue) {
                sender.stream(request, spoken: spoken)
            }
            for try await delta in VoiceStream.events(from: lines, wireFormat: credential.wireFormat) {
                switch delta {
                case let .text(text):
                    if let start, await !start.textArrived() { return .cancelled }
                    if speech.result.firstTextAt == nil { speech.result.firstTextAt = Date() }
                    speech.result.text += text
                    sceneFeed?.add(text)
                    var turn = shaped?.speech
                    let steps = speech.filter.text(text, shaped: &turn)
                    if let turn { shaped?.speech = turn }
                    await perform(steps, &speech)

                case .textBlockEnded:
                    // The text block's own stop gives the chunker a flush point ahead of a tool call; with text held it waits for the next event.
                    var turn = shaped?.speech
                    let steps = speech.filter.textBlockEnded(shaped: &turn)
                    if let turn { shaped?.speech = turn }
                    await perform(steps, &speech)

                case let .toolCallStarted(name):
                    await toolNamed(name, &speech)

                case let .toolCall(name, json):
                    await toolNamed(name, &speech)
                    // Held, not pushed: `ToolCallFrame` needs the JSON input decoded first.
                    speech.result.toolName = name
                    speech.result.toolJSON = json

                case let .finished(stopReason):
                    // The caller's exit emits `LLMResponseEndFrame`, exactly once.
                    await settle(&speech)
                    speech.result.stopReason = stopReason

                case let .providerError(message):
                    return .failed(message)

                case let .usage(usage):
                    // Not traced here: this runs again for the retry, and two usage lines would miscount calls.
                    speech.result.usage = usage

                case .unknown:
                    // An unknown content block is dropped; it exists only to diagnose an empty response.
                    continue
                }
            }
        } catch {
            // Classify by `Task.isCancelled`: a cancelled transport throws `URLError(.cancelled)`, not `CancellationError`.
            guard !Task.isCancelled else { return .cancelled }
            return .failed("Could not reach the model: \(error.localizedDescription)")
        }
        var turn = shaped?.speech
        let steps = speech.filter.streamEnded(shaped: &turn)
        if let turn { shaped?.speech = turn }
        await perform(steps, &speech)
        var result = speech.result
        // Strip cue markers from every copy: history, router and author read `text`; Jev reads `spokenText`.
        let cleaned = ToolMarkupStripper.strip(CueMarkers.strip(result.text))
        result.wroteToolMarkup = cleaned.sawMarkup
        result.text = OnlyWordsFilter.strip(LeadingLabelStripper.strip(cleaned.text))
        result.spokenText = CueMarkers.strip(result.spokenText)
        return .done(result)
    }


    private func spokenFilterConfig(canRecall: Bool) -> SpokenFilterConfig {
        SpokenFilterConfig(shaped: shaped != nil,
                           planSentences: shaped?.speech.planSentences.sorted() ?? [],
                           replyLimit: shaped?.speech.replyGuard.limit.config ?? .none,
                           canRecall: canRecall, holdsUnspokenTail: holdsUnspokenTail,
                           chunker: speechChunker,
                           agentClaims: shaped?.speech.agentClaims,
                           keepsQuestion: shaped?.speech.replyGuard.keepsQuestion == true ? true : nil)
    }

    static func decode(toolJSON json: String) -> [String: String] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let fields = object as? [String: Any]
        else { return [:] }

        var result: [String: String] = [:]
        for (key, value) in fields {
            if let string = value as? String {
                result[key] = string
            } else if JSONSerialization.isValidJSONObject(value),
                      let nested = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                // Re-serialised as JSON: a Swift description is not JSON.
                result[key] = String(decoding: nested, as: UTF8.self)
            } else {
                result[key] = String(describing: value)
            }
        }
        return result
    }
}

/// A final plan before the first text takes the reply over; after it, it is merged.
actor ReplyStart {
    private var started = false
    private var replaced = false

    func textArrived() -> Bool {
        guard !replaced else { return false }
        started = true
        return true
    }

    func replaceIfSilent() -> Bool {
        guard !started, !replaced else { return false }
        replaced = true
        return true
    }
}

/// Holds provisional model text until the parallel turn router decides whether this is a real turn.
/// Once opened, later deltas pass through; suppression discards both buffered and future text.
private actor ResponseReleaseGate {
    private enum State { case pending, open, suppressed }
    private enum Event { case text(String), textBlockEnded }

    private var state: State
    private var began = false
    private var buffered: [Event] = []

    init(initiallyOpen: Bool) {
        state = initiallyOpen ? .open : .pending
    }

    func begin(push: Push) async {
        guard case .open = state, !began else { return }
        began = true
        await push(LLMResponseStartFrame())
    }

    func text(_ value: String, push: Push) async {
        switch state {
        case .pending: buffered.append(.text(value))
        case .open: await ensureBegan(push: push); await push(LLMTextFrame(delta: value))
        case .suppressed: break
        }
    }

    func textBlockEnded(push: Push) async {
        switch state {
        case .pending: buffered.append(.textBlockEnded)
        case .open: await ensureBegan(push: push); await push(LLMTextBlockEndFrame())
        case .suppressed: break
        }
    }

    func resolve(shouldRespond: Bool, push: Push) async {
        guard case .pending = state else { return }
        guard shouldRespond else {
            state = .suppressed
            buffered.removeAll(keepingCapacity: false)
            return
        }
        state = .open
        await ensureBegan(push: push)
        let waiting = buffered
        buffered.removeAll(keepingCapacity: false)
        for event in waiting {
            switch event {
            case let .text(value): await push(LLMTextFrame(delta: value))
            case .textBlockEnded: await push(LLMTextBlockEndFrame())
            }
        }
    }

    func discardPending() -> Bool {
        guard case .pending = state else { return false }
        let hadText = buffered.contains { if case .text = $0 { return true } else { return false } }
        buffered.removeAll(keepingCapacity: false)
        return hadText
    }

    /// Spoken at once when open, held while pending, never when suppressed.
    func line(_ text: String, push: Push) async {
        switch state {
        case .pending: buffered += [.text(text), .textBlockEnded]
        case .open:
            await ensureBegan(push: push)
            await push(LLMTextFrame(delta: text))
            await push(LLMTextBlockEndFrame())
        case .suppressed: break
        }
    }

    /// Held text is discarded: it is the sentence this line corrects.
    func notice(_ text: String, push: Push) async {
        if case .pending = state {
            state = .suppressed
            buffered.removeAll(keepingCapacity: false)
        }
        await ensureBegan(push: push)
        await push(LLMTextFrame(delta: text))
        await push(LLMTextBlockEndFrame())
    }

    var hasBegun: Bool { began }

    private func ensureBegan(push: Push) async {
        guard !began else { return }
        began = true
        await push(LLMResponseStartFrame())
    }
}
