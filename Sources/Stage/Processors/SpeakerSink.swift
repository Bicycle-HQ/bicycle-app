import Foundation
import Base
import RuntimeCore

// Reports go to `SpokenReplyHistory`, then upstream to `InterruptionController` and
// `ConfirmationGate`; sending them downstream leaves barge-in disarmed.

/// `TTSStartedFrame`/`TTSStoppedFrame` go both directions (readers on both sides); `SpokenTextFrame` goes upstream only.
public actor SpeakerSink: FrameProcessor {
    private let speaker: QueueSpeaker
    private let playedReplySeconds: (@Sendable () -> Double?)?
    /// Must be the same instance `AssistantContextAggregator` gets. `nil` means a chain with no conversation history.
    private let history: SpokenReplyHistory?
    private var hasStartedReply = false

    /// Owner of the open reply. An owned question has no `LLMResponseEndFrame`, so a
    /// `SpeechCancelFrame` for its owner must push `TTSStoppedFrame` itself.
    private var activeOwner: String?

    /// Replaced on interruption; stops a resumed delivery from speaking a turn the user
    /// interrupted, which the epoch alone does not guard.
    private var turnToken = UUID()

    private var replyPosition: (turn: UUID?, reply: UUID, units: Int)?
    /// Positioned playback records go upstream through this whatever turn they belong to; they are keyed by reply.
    private var latestPush: Push?

    private let fireCue: @Sendable (Address) -> Void
    private let cueCharactersPerSecond: Double?
    private let sleep: @Sendable (Duration) async -> Void
    /// A reply's stop cancels only cues of earlier replies, so a queued reply's cues survive.
    private var cueTasks: [UUID: (epoch: Int, task: Task<Void, Never>)] = [:]
    /// Cues of a chunk the queue refused; they fire at the start of the next chunk spoken.
    private var carriedCues: [Cue] = []
    private var floorHolder: QueueSpeaker.Floor?

    // Every reply transition changes this state synchronously, before any await, so code running
    // during a push never sees a half-made state.

    /// Each reply is stopped once: a line that joined an open reply closes it a second time.
    private var replyEpoch = 0
    /// The only reply a stop is accepted for.
    private var openEpoch: Int?
    /// Replies close in order, so reply `e` is closed exactly when `closedEpoch >= e`.
    private var closedEpoch: Int?
    private var modelResponseOpen = false

    /// Its text is queued at once; its `TTSStartedFrame` waits until the reply before it stops.
    private struct QueuedReply {
        let epoch: Int
        let owner: String?
        let turn: UUID?
        var texts: [String] = []
        var spoken: [(text: String, token: UUID, push: Push)] = []
        var finishedEarly = false
        var queuedAt = SpeechTrace.now()
        var responseTurn: UUID? = nil
    }
    private var queuedReplies: [QueuedReply] = []
    /// An event's reply has the event's operation id here, so `cutReply(ofTurn:)` can find it.
    private var openResponseTurn: UUID?
    /// Opened from the queue; its played starts and own close wait here so none overtakes its start.
    private var announcing: QueuedReply?
    private(set) var replyTarget: HoldTargetFrame?
    private var replyTexts: [String] = []

    // Read-along: a chunk cut mid-sentence and the chunks after it to the sentence's end form one sentence.

    private var readAlongSentences: [Int: (text: String, surfaces: [ReadAlong.Surface])] = [:]
    private var planSurfaces: (turn: UUID, surfaces: [ReadAlong.Surface])?
    private var readAlongNumber = 0
    private var readAlongOpen = false

    /// `cueCharactersPerSecond` is one rate on every audio route.
    public init(speaker: QueueSpeaker, playedReplySeconds: (@Sendable () -> Double?)? = nil,
                fireCue: @escaping @Sendable (Address) -> Void = { _ in },
                cueCharactersPerSecond: Double? = BicycleCloudSpeechSession.fallbackCharactersPerSecond,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await sleepWithoutStalling(for: $0) },
                history: SpokenReplyHistory?) {
        self.speaker = speaker
        self.playedReplySeconds = playedReplySeconds
        self.history = history
        self.fireCue = fireCue
        self.cueCharactersPerSecond = cueCharactersPerSecond
        self.sleep = sleep
    }

    public init(queue: SpeechQueue, playedReplySeconds: (@Sendable () -> Double?)? = nil,
                fireCue: @escaping @Sendable (Address) -> Void = { _ in },
                cueCharactersPerSecond: Double? = BicycleCloudSpeechSession.fallbackCharactersPerSecond,
                sleep: @escaping @Sendable (Duration) async -> Void = { try? await sleepWithoutStalling(for: $0) },
                history: SpokenReplyHistory?) {
        self.init(speaker: QueueSpeaker(queue: queue), playedReplySeconds: playedReplySeconds,
                  fireCue: fireCue, cueCharactersPerSecond: cueCharactersPerSecond, sleep: sleep,
                  history: history)
    }

    /// Read by `InterruptionController` on every partial without an actor hop.
    public nonisolated var replyEndedNow: Bool { replyEnded.value }
    private nonisolated let replyEnded = LiveFlag()

    /// History hears it first, so a reply is committed before its stop disarms barge-in.
    private func report(_ frame: any Frame, push: Push) async {
        await history?.observe(frame)
        await push(frame, .upstream)
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        latestPush = push
        switch frame {
        case let ttsText as TTSTextFrame:
            // Positioned before any await, so positions follow the reply's text order.
            let position = ttsText.owner == nil ? nextPosition(ttsText.chunk.text) : nil
            ReplayInput.line("chunk", [("part", "voice_reply")], text: ttsText.chunk.text)
            await settleLostReplies(push: push)
            let tokenAtEntry = turnToken

            // Routed synchronously. While replies wait, a chunk belongs to the last of them, never to a new reply.
            var queued = false
            if hasStartedReply, closedEpoch == replyEpoch {
                beginQueuedReply(owner: ttsText.owner)
                queued = true
            } else if !queuedReplies.isEmpty {
                queued = true
            } else if !hasStartedReply {
                openReply(owner: ttsText.owner, turn: replyTarget?.turn)
                await speaker.beginReply()
                guard turnToken == tokenAtEntry else { return .consumed }
                await push(TTSStartedFrame(), .upstream)
                // Both directions: `InterruptionController` is upstream, `TraceProcessor` sits at the tail.
                await push(TTSStartedFrame(), .downstream)
            }

            // A barge-in during the pushes above moved `turnToken`; skip speaking the silenced turn.
            guard turnToken == tokenAtEntry else { return .consumed }
            // A turn that claimed the floor while this reply was open speaks inside it, so its end frees the floor.
            if !queued, queuedReplies.isEmpty, case .replyPending = speaker.currentFloor {
                floorHolder = speaker.replyOpened(turn: replyTarget?.turn)
            }
            if queued, !queuedReplies.isEmpty {
                queuedReplies[queuedReplies.count - 1].texts.append(ttsText.chunk.text)
            } else {
                replyTexts.append(ttsText.chunk.text)
            }
            await speakChunk(ttsText, position: position, token: tokenAtEntry, push: push)
            return .consumed

        case let target as HoldTargetFrame:
            replyTarget = target
            return .consumed

        case let planned as TurnPlanFrame:
            if !planned.held, let turn = planned.turnID {
                let surfaces = ReadAlong.surfaces(of: planned.plan)
                planSurfaces = (turn, surfaces)
                Trace.line("read-along plan surfaces turn=\(turn.uuidString.prefix(8).lowercased())"
                           + " version=\(planned.plan.version) surfaces=\(ReadAlong.traceName(surfaces))")
            }
            return .pass

        case let start as LLMResponseStartFrame:
            modelResponseOpen = true
            replyPosition = start.replyID.map { (start.turnID, $0, 0) }
            return .pass

        case let cancel as SpeechCancelFrame:
            // Cuts one owner's speech only; a reply the person is listening to keeps running. Passed on, not consumed.
            let tokenAtEntry = turnToken
            let cutWholeReply = await speaker.cancel(owner: cancel.owner)
            queuedReplies.removeAll { $0.owner == cancel.owner }

            // No `LLMResponseEndFrame` will close this reply. `turnToken` is re-checked because
            // `speaker.cancel` awaits.
            if turnToken == tokenAtEntry, hasStartedReply,
               activeOwner == cancel.owner || cutWholeReply {
                replyTarget = nil
                hasStartedReply = false
                replyEnded.set(true)
                openEpoch = nil
                openResponseTurn = nil
                queuedReplies.removeAll()
                announcing = nil
                activeOwner = nil
                turnToken = UUID() // invalidates the conventional drain's completion
                cancelCueTasks()
                dropCarriedCues(reason: "reply cancelled")
                readAlongEnded(reason: "reply_cancelled")
                releaseFloor()
                await report(TTSStoppedFrame(), push: push)
                await push(TTSStoppedFrame(), .downstream)
            }
            return .pass

        case is LLMResponseEndFrame:
            modelResponseOpen = false
            replyPosition = nil
            let tokenAtEnd = turnToken
            replyTarget = nil
            // Keeps the interruption gate armed while queued PCM drains; the callback fires after the final buffer.
            let epoch = hasStartedReply ? replyEpoch : nil
            if let epoch { closedEpoch = epoch }
            // An end with no reply open stands only while no reply has opened since.
            let emptyEndEpoch = epoch == nil ? replyEpoch : nil
            await speaker.finishReply { [weak self] in
                Task {
                    await self?.replyPlaybackFinished(token: tokenAtEnd, push: push, epoch: epoch,
                                                      emptyEndEpoch: emptyEndEpoch)
                }
            }
            return .pass

        case let outcome as OutcomeFrame:
            // A turn that said nothing keeps its floor claim; free it here or later captions wait the 20 s ceiling.
            if let turn = outcome.turn, speaker.currentFloor == .replyPending(turn), !Self.speaks(outcome.outcome) {
                speaker.releaseFloor(heldBy: .replyPending(turn))
                Trace.line("floor: released, turn \(turn) had no reply (\(Self.caseName(outcome.outcome)))")
            }
            // A turn left unanswered never opens a reply, so nothing else frees its floor claim before the 20 s ceiling.
            else if outcome.turn == nil, case let .abandoned(reason) = outcome.outcome, reason != .bargeIn,
                    !hasStartedReply, queuedReplies.isEmpty {
                speaker.releaseUnansweredClaim()
                return .pass
            }
            // A confirmed dispatch has no LLM text, so the speaker gets its line here. `.replace`
            // cuts queued speech; `.append` keeps it.
            guard case let .dispatched(_, spoken, announces) = outcome.outcome else { return .pass }
            // Never manufacture an "I'll dispatch" narration after an answer already being spoken.
            guard !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .pass }
            var tokenAtEntry = turnToken

            if announces == .replace {
                // The model's own reply being cut: history commits it now, marked where hearing stopped.
                let cutsModelReply = hasStartedReply && activeOwner == nil && !replyTexts.isEmpty
                let stopsOpenReply = hasStartedReply && !cutsModelReply
                let openSeconds = stopsOpenReply ? (playedReplySeconds?() ?? 0) : 0
                await speaker.interrupt(reason: "replaced by a dispatch line")
                guard turnToken == tokenAtEntry else { return .pass }
                // A start of a cut-reply chunk still hopping here must not schedule a cue against the line.
                turnToken = UUID()
                tokenAtEntry = turnToken
                cancelCueTasks()
                dropCarriedCues(reason: "replaced by a dispatch line")
                readAlongEnded(reason: "replaced_by_dispatch_line")
                replyTarget = nil
                queuedReplies.removeAll()
                announcing = nil
                if cutsModelReply {
                    Trace.line("reply replaced by a dispatch line: committed as cut")
                    await report(ReplyReplacedFrame(), push: push)
                    guard turnToken == tokenAtEntry else { return .pass }
                } else if stopsOpenReply, hasStartedReply {
                    Trace.line("reply \(openEpoch.map(String.init) ?? "-") replaced by a dispatch line: stopped")
                    _ = endReplyState(epoch: openEpoch)
                    await report(TTSStoppedFrame(playedSeconds: openSeconds), push: push)
                    await push(TTSStoppedFrame(), .downstream)
                    guard turnToken == tokenAtEntry else { return .pass }
                }
            }

            // Appending joins the model's open reply so `finishReply` closes it once; `.replace` always opens its own.
            if announces == .append {
                await settleLostReplies(push: push)
                guard turnToken == tokenAtEntry else { return .pass }
            }
            let joinsOpenReply = announces == .append && hasStartedReply && closedEpoch != replyEpoch
            let queuesBehind = announces == .append && hasStartedReply && !joinsOpenReply
            let opensModelReply = announces == .append && !hasStartedReply && modelResponseOpen

            if queuesBehind {
                beginQueuedReply(owner: nil)
                queuedReplies[queuedReplies.count - 1].texts.append(spoken)
            } else if !joinsOpenReply {
                openReply(owner: nil, turn: replyTarget?.turn)
                await speaker.beginReply()
                guard turnToken == tokenAtEntry else { return .pass }
                await push(TTSStartedFrame(), .upstream)
                await push(TTSStartedFrame(), .downstream)
            }
            guard turnToken == tokenAtEntry else { return .pass }

            if joinsOpenReply {
                // `SpeechQueue.enqueue` runs `onStart` only for a session's first chunk, so the
                // start is pushed here, before the enqueue, so a barge-in still drops the line.
                await utteranceStarted(text: spoken, token: tokenAtEntry, push: push, epoch: replyEpoch)
                guard turnToken == tokenAtEntry else { return .pass }
            }

            let lineToken = tokenAtEntry
            let lineEpoch = replyEpoch
            await speaker.speak(
                SpeechChunk(text: spoken, isMidSentence: false),
                onStart: { [weak self] in
                    Task { await self?.utteranceStarted(text: spoken, token: lineToken, push: push,
                                                        epoch: lineEpoch) }
                }
            )
            // Closing here would end the session mid-answer; the model's own end closes it.
            if joinsOpenReply || opensModelReply, modelResponseOpen, lineEpoch == replyEpoch,
               closedEpoch != lineEpoch {
                Trace.line(joinsOpenReply
                    ? "dispatch line joined reply \(lineEpoch); the model's end closes it"
                    : "dispatch line opened reply \(lineEpoch); the model's end closes it")
                return .pass
            }
            let epoch = replyEpoch
            closedEpoch = epoch
            await speaker.finishReply { [weak self] in
                Task { await self?.replyPlaybackFinished(token: lineToken, push: push, epoch: epoch) }
            }
            return .pass

        default:
            return .pass
        }
    }

    /// The user asked for silence: the tail is destroyed, not spoken. Read as a barge-in.
    public func interrupted(push: Push) async {
        await interrupted(reason: .bargeIn, push: push)
    }

    /// Speech is cut first so the queue's report of what the cut took is ready for history.
    public func interrupted(reason: InterruptionReason, push: Push) async {
        latestPush = push
        await reset(reason: Self.label(reason))
        await history?.interrupted(reason: reason)
    }

    public enum TurnReplyCut: Sendable, Equatable {
        case cut(reply: Int)
        /// It waits behind another reply, a reply waits behind it, or its text is still being written.
        case kept(reply: Int, reason: String)
        case none
    }

    /// Stops `turn`'s reply when it is open, complete, and nothing waits behind it. A direct call,
    /// not a frame, which would wait behind the turn in progress.
    public func cutReply(ofTurn turn: UUID, reason: String) async -> TurnReplyCut {
        if let queued = queuedReplies.first(where: { $0.responseTurn == turn }) {
            return .kept(reply: queued.epoch, reason: "queued-behind-reply")
        }
        guard hasStartedReply, let open = openEpoch, openResponseTurn == turn else { return .none }
        guard announcing == nil, queuedReplies.isEmpty else { return .kept(reply: open, reason: "reply-behind") }
        guard let closed = closedEpoch, closed >= open else { return .kept(reply: open, reason: "still-written") }
        guard let push = latestPush else { return .kept(reply: open, reason: "no-push") }
        let seconds = playedReplySeconds?() ?? 0
        // State first, before any await.
        turnToken = UUID()
        let token = turnToken
        replyTarget = nil
        replyTexts = []
        hasStartedReply = false
        replyEnded.set(true)
        openEpoch = nil
        openResponseTurn = nil
        announcing = nil
        activeOwner = nil
        cancelCueTasks()
        dropCarriedCues(reason: reason)
        readAlongEnded(reason: "reply_cut_stale")
        releaseFloor()
        Trace.line("reply \(open) cut: \(reason)")
        await speaker.interrupt(reason: reason)
        guard turnToken == token else { return .cut(reply: open) }
        await report(ReplyReplacedFrame(), push: push)
        guard turnToken == token else { return .cut(reply: open) }
        await report(TTSStoppedFrame(playedSeconds: seconds), push: push)
        await push(TTSStoppedFrame(), .downstream)
        return .cut(reply: open)
    }

    static func label(_ reason: InterruptionReason) -> String {
        switch reason {
        case .bargeIn: "barge-in"
        case .stopped: "pipeline stop"
        case .superseded: "superseded by a new turn"
        case .replyCut: "reply stopped"
        }
    }

    private func reset(reason: String) async {
        if ProcessInfo.processInfo.environment["CANVAS_TRACE"] == "1" {
            FileHandle.standardError.write(Data("[canvas frame] speaker reset reason=\(reason) -> SpeechQueue.interrupt (active PocketTTS session is cancelled)\n".utf8))
        }
        SpeechStart.cutAll(reason: reason)
        replyTarget = nil
        replyTexts = []
        turnToken = UUID()
        hasStartedReply = false
        replyEnded.set(true)
        openEpoch = nil
        openResponseTurn = nil
        queuedReplies.removeAll()
        announcing = nil
        modelResponseOpen = false
        replyPosition = nil
        activeOwner = nil
        cancelCueTasks()
        dropCarriedCues(reason: reason)
        readAlongSentences = [:]
        readAlongEnded(reason: reason)
        floorHolder = nil
        // Also frees the floor.
        await speaker.interrupt(reason: reason)
    }

    private func nextPosition(_ text: String) -> SpokenPosition? {
        guard let open = replyPosition else { return nil }
        let length = SpokenUnits.count(text)
        replyPosition?.units += length
        return SpokenPosition(turn: open.turn, reply: open.reply, start: open.units, length: length)
    }

    // MARK: Speaking one chunk

    /// `onPlayed` is the only report meaning the chunk was heard; it arrives off this actor.
    private func speakChunk(_ ttsText: TTSTextFrame, position: SpokenPosition?, token tokenAtEntry: UUID,
                             push: Push) async {
        let carried = carriedCues.map { Cue(offset: 0, address: $0.address, walk: $0.walk) }
        carriedCues = []
        let cues = carried + ttsText.cues
        let epoch = replyEpoch
        var onStarted: (@Sendable () -> Void)?
        if !cues.isEmpty {
            onStarted = { [weak self] in
                let startedAt = ContinuousClock.now
                Task { await self?.chunkStarted(cues, startedAt: startedAt, token: tokenAtEntry, epoch: epoch) }
            }
        }
        // Set on the player's thread before the chunk's report; places a cut past the chunk's first word.
        let started = position.map { _ in StartedFlag() }
        if let started {
            let cueStart = onStarted
            onStarted = {
                started.set()
                cueStart?()
            }
        }
        if ttsText.owner == nil, let number = readAlongChunk(ttsText.chunk) {
            let before = onStarted
            onStarted = { [weak self] in
                before?()
                Task { await self?.readAlongStarted(number, token: tokenAtEntry) }
            }
        }
        let accepted = await speaker.speak(
            ttsText.chunk,
            owner: ttsText.owner,
            onStart: { [weak self] in
                Task {
                    await self?.utteranceStarted(
                        text: ttsText.chunk.text, token: tokenAtEntry, push: push, epoch: epoch
                    )
                }
            },
            onStarted: onStarted,
            onPlayed: { [weak self] playback in
                let didStart = started?.value ?? false
                Task {
                    await self?.utterancePlayed(playback, position: position, started: didStart,
                                                token: tokenAtEntry, push: push)
                }
            }
        )
        // Refused: its cues go on the next chunk instead of being lost.
        if !accepted, !cues.isEmpty, turnToken == tokenAtEntry {
            carriedCues = cues
            Trace.line("cue carried count=\(cues.count) reason=chunk not spoken")
        }
    }

    // MARK: Read-along

    private func readAlongChunk(_ chunk: SpeechChunk) -> Int? {
        let first = !readAlongOpen
        if first {
            readAlongNumber &+= 1
            let turn = replyPosition?.turn ?? replyTarget?.turn
            let surfaces = planSurfaces.flatMap { $0.turn == turn ? $0.surfaces : nil } ?? []
            readAlongSentences[readAlongNumber] = (chunk.text, surfaces)
        } else if let sentence = readAlongSentences[readAlongNumber] {
            let before = sentence.text
            let seamHasSpace = before.last?.isWhitespace == true || chunk.text.first?.isWhitespace == true
            readAlongSentences[readAlongNumber] = (
                before + (seamHasSpace || before.isEmpty ? "" : " ") + chunk.text, sentence.surfaces
            )
        } else {
            readAlongSentences[readAlongNumber] = (chunk.text, [])
        }
        readAlongOpen = chunk.isMidSentence
        return first ? readAlongNumber : nil
    }

    private func readAlongStarted(_ number: Int, token: UUID) {
        guard turnToken == token, let sentence = readAlongSentences[number] else { return }
        readAlongSentences = readAlongSentences.filter { $0.key >= number }
        ReadAlong.sentenceStarted(sentence.text, surfaces: sentence.surfaces)
    }

    /// A cut ends the sentence being assembled; a natural end does not, since a queued reply may be mid-sentence.
    private func readAlongEnded(reason: String, cut: Bool = true) {
        if cut { readAlongOpen = false }
        ReadAlong.ended(reason: reason.replacingOccurrences(of: " ", with: "_"))
    }

    // MARK: Cues

    /// Each cue fires after `offset ÷ rate`, less the hop time; offset 0 or no rate fires at once.
    private func chunkStarted(_ cues: [Cue], startedAt: ContinuousClock.Instant, token: UUID, epoch: Int) {
        guard turnToken == token else { return }
        let elapsed = Self.seconds(startedAt.duration(to: .now))
        for cue in cues {
            let due = cueCharactersPerSecond.map { Double(cue.offset) / $0 } ?? 0
            let delay = due - elapsed
            guard delay > 0 else {
                fire(cue, delayMilliseconds: Int((due * 1000).rounded()))
                continue
            }
            let id = UUID()
            let sleep = sleep
            cueTasks[id] = (epoch, Task { [weak self] in
                await sleep(.milliseconds(Int((delay * 1000).rounded())))
                guard !Task.isCancelled else { return }
                await self?.fireDelayed(id, cue, due: due, token: token)
            })
        }
    }

    private func fireDelayed(_ id: UUID, _ cue: Cue, due: Double, token: UUID) {
        guard cueTasks.removeValue(forKey: id) != nil, turnToken == token else { return }
        fire(cue, delayMilliseconds: Int((due * 1000).rounded()))
    }

    private func fire(_ cue: Cue, delayMilliseconds: Int) {
        let address = cue.address
        // Only the walk and the person's own request move a presentation skill island; a walk's own steps go through.
        if !cue.walk, let skill = PresentationSkillRegistry.shared.islandSkill(address.surface),
           PresentationSkill.normalisedID(skill) != PresentationSkill.generalID {
            Trace.line("cue skipped surface=\(address.surface) part=\(address.part ?? "-") reason=skill island walk=no")
            return
        }
        Trace.line(
            "cue fire surface=\(address.surface) part=\(address.part ?? "-") delayMs=\(delayMilliseconds)"
                + (cue.walk ? " walk=yes" : ""))
        fireCue(address)
    }

    /// A fired cue stays fired. With `through`, a reply queued behind keeps its cues.
    private func cancelCueTasks(through epoch: Int? = nil) {
        guard !cueTasks.isEmpty else { return }
        for (id, entry) in cueTasks where epoch.map({ entry.epoch <= $0 }) ?? true {
            entry.task.cancel()
            cueTasks[id] = nil
        }
    }

    private func dropCarriedCues(reason: String) {
        guard !carriedCues.isEmpty else { return }
        for cue in carriedCues {
            Trace.line(
                "cue dropped surface=\(cue.address.surface) part=\(cue.address.part ?? "-") reason=\(reason)")
        }
        carriedCues = []
    }

    private static func speaks(_ outcome: TurnOutcome) -> Bool {
        guard case let .dispatched(_, spoken, _) = outcome else { return false }
        return !spoken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func caseName(_ outcome: TurnOutcome) -> String {
        String(String(describing: outcome).prefix(80))
    }

    private func releaseFloor() {
        speaker.releaseFloor(heldBy: floorHolder)
        floorHolder = nil
    }

    private static func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    /// Upstream only, for `ConfirmationGate`'s answer clock; Decide keys reports by reply.
    private func utterancePlayed(_ playback: UtterancePlayback, position: SpokenPosition?, started: Bool,
                                 token: UUID, push: Push) async {
        let frame = UtterancePlayedFrame(playback: playback, position: position, started: started)
        guard turnToken == token else {
            if position != nil { await (latestPush ?? push)(frame, .upstream) }
            return
        }
        await report(frame, push: push)
    }

    /// The only lifecycle signal tied to the audio device. `SpokenTextFrame` is pushed at first
    /// sample, so a barge-in never commits unplayed chunks as heard.
    private func utteranceStarted(text: String, token: UUID, push: Push, epoch: Int? = nil) async {
        guard turnToken == token else { return }
        if let epoch, let index = queuedReplies.firstIndex(where: { $0.epoch == epoch }) {
            queuedReplies[index].spoken.append((text, token, push))
            return
        }
        if let epoch, announcing?.epoch == epoch {
            announcing?.spoken.append((text, token, push))
            return
        }
        ReplayInput.line("reply_audio_start", text: text)
        await report(SpokenTextFrame(text: text), push: push)
        await push(SpeechStartedFrame(text: text), .upstream)
        // Also downstream: the tail trace stage times first audio from it.
        await push(SpeechStartedFrame(text: text), .downstream)
    }

    private func beginQueuedReply(owner: String?) {
        replyEpoch &+= 1
        var queued = QueuedReply(epoch: replyEpoch, owner: owner, turn: replyTarget?.turn)
        queued.responseTurn = replyPosition?.turn
        queuedReplies.append(queued)
        SpeechStart.opened(op: speechOp(epoch: replyEpoch, turn: replyTarget?.turn))
        Trace.line("reply \(replyEpoch) queued: reply \(openEpoch.map(String.init) ?? "-") is closed and still playing")
    }

    // MARK: Reply transitions (fix round 3)

    private func openReply(owner: String?, turn: UUID?) {
        replyEpoch &+= 1
        hasStartedReply = true
        replyEnded.set(false)
        openEpoch = replyEpoch
        openResponseTurn = replyPosition?.turn
        cancelCueTasks(through: replyEpoch - 1)
        dropCarriedCues(reason: "new reply")
        replyTexts = []
        floorHolder = speaker.replyOpened(turn: turn)
        activeOwner = owner
        SpeechStart.opened(op: speechOp(epoch: replyEpoch, turn: turn))
    }

    private func speechOp(epoch: Int, turn: UUID?) -> String {
        "\(turn.map { String($0.uuidString.prefix(8)) } ?? "-")/r\(epoch)"
    }

    /// Stops the open reply and opens the queued one in the same synchronous step.
    private func endReplyState(epoch: Int?) -> QueuedReply? {
        announcing = nil
        hasStartedReply = false
        replyEnded.set(true)
        openEpoch = nil
        openResponseTurn = nil
        activeOwner = nil
        cancelCueTasks(through: epoch)
        dropCarriedCues(reason: "reply ended")
        readAlongEnded(reason: "reply_end", cut: false)
        guard !queuedReplies.isEmpty else {
            releaseFloor()
            return nil
        }
        // The queued reply takes the floor over; releasing it in between would let a waiting notice in.
        let next = queuedReplies.removeFirst()
        hasStartedReply = true
        replyEnded.set(false)
        openEpoch = next.epoch
        openResponseTurn = next.responseTurn
        replyTexts = next.texts
        activeOwner = next.owner
        floorHolder = speaker.replyOpened(turn: next.turn)
        announcing = next
        Trace.line("reply \(next.epoch) opened after the reply before it stopped")
        SpeechStart.wait("behind the previous reply", ms: SpeechTrace.since(next.queuedAt),
                         op: speechOp(epoch: next.epoch, turn: next.turn))
        return next
    }

    private func stopReply(epoch: Int?, seconds: Double, token: UUID, push: Push) async {
        let next = endReplyState(epoch: epoch)
        ReplayInput.line("reply_audio_stop", [("played", String(format: "%.3f", seconds))])
        await report(TTSStoppedFrame(playedSeconds: seconds), push: push)
        // `InterruptionController` reads the upstream copy; the tail trace and UI read the downstream copy.
        await push(TTSStoppedFrame(), .downstream)
        if next != nil { await announceOpened(token: token, push: push) }
    }

    private func announceOpened(token: UUID, push: Push) async {
        guard let opening = announcing else { return }
        await speaker.beginReply()
        guard turnToken == token, announcing?.epoch == opening.epoch else { return }
        await push(TTSStartedFrame(), .upstream)
        await push(TTSStartedFrame(), .downstream)
        while turnToken == token, announcing?.epoch == opening.epoch,
              let started = announcing?.spoken.first {
            announcing?.spoken.removeFirst()
            await report(SpokenTextFrame(text: started.text), push: push)
            await push(SpeechStartedFrame(text: started.text), .upstream)
            await push(SpeechStartedFrame(text: started.text), .downstream)
        }
        guard turnToken == token, let opened = announcing, opened.epoch == opening.epoch else { return }
        announcing = nil
        if opened.finishedEarly {
            await replyPlaybackFinished(token: token, push: push, epoch: opened.epoch)
        }
    }

    /// Safety net: the newest reply is closed and the queue idle, but its close never came back.
    /// Stop it so nothing queues behind it.
    private func settleLostReplies(push: Push) async {
        while hasStartedReply, announcing == nil, let open = openEpoch,
              let closed = closedEpoch, closed >= open {
            let token = turnToken
            guard !(await speaker.queue.isPlaying) else { return }
            let seconds = (await speaker.lastReplyPlayedSeconds) ?? playedReplySeconds?() ?? 0
            guard turnToken == token, openEpoch == open, announcing == nil else { return }
            Trace.line("reply \(open) stopped here: its input is closed, nothing is playing, and its close never came")
            await stopReply(epoch: open, seconds: seconds, token: token, push: push)
            guard turnToken == token else { return }
        }
    }

    /// A stop is accepted only for the open reply; a queued reply's close is kept; anything else is a late echo.
    private func replyPlaybackFinished(token: UUID, push: Push, epoch: Int? = nil,
                                       emptyEndEpoch: Int? = nil) async {
        // A barge-in replaces the token before cancelling the player, so an old reply cannot disarm the next one's gate.
        guard turnToken == token else { return }
        if let epoch {
            if let index = queuedReplies.firstIndex(where: { $0.epoch == epoch }) {
                queuedReplies[index].finishedEarly = true
                // The queue plays in order, so every earlier reply has played too, even if its close was dropped.
                for earlier in queuedReplies.indices where queuedReplies[earlier].epoch < epoch {
                    queuedReplies[earlier].finishedEarly = true
                }
                if announcing != nil {
                    announcing?.finishedEarly = true
                    return
                }
                guard let open = openEpoch, let closed = closedEpoch, closed >= open else { return }
                // Its own seconds: the queued reply's session ended after it and overwrote the last played count.
                let seconds = (await speaker.openReplyPlayedSeconds) ?? playedReplySeconds?() ?? 0
                guard turnToken == token, openEpoch == open, announcing == nil else { return }
                Trace.line("reply \(open) stopped: reply \(epoch) behind it has played, and its own close never came")
                await stopReply(epoch: open, seconds: seconds, token: token, push: push)
                return
            }
            if announcing?.epoch == epoch {
                announcing?.finishedEarly = true
                return
            }
            guard epoch == openEpoch else {
                Trace.line("reply stop skipped: reply \(epoch) is not the open one")
                return
            }
        } else {
            guard !hasStartedReply, queuedReplies.isEmpty, emptyEndEpoch.map({ $0 == replyEpoch }) ?? true else {
                Trace.line("reply stop skipped: a reply opened after the close with no reply")
                return
            }
        }
        var seconds = 0.0
        if epoch != nil {
            // The reply is over from here, not from the stop below, which waits on the queue and travels upstream.
            replyEnded.set(true)
            seconds = (await speaker.lastReplyPlayedSeconds) ?? playedReplySeconds?() ?? 0
        }
        guard turnToken == token else { return }
        if let epoch {
            guard epoch == openEpoch, announcing == nil else { return }
        } else {
            guard !hasStartedReply, queuedReplies.isEmpty, emptyEndEpoch.map({ $0 == replyEpoch }) ?? true
            else { return }
        }
        await stopReply(epoch: epoch, seconds: seconds, token: token, push: push)
    }
}

private final class StartedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var started = false

    func set() {
        lock.lock()
        started = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return started
    }
}
