import Foundation
import Base
import KnowledgeBase
import VoiceTurn

// The only place a DispatchFrame is built: every send_to_session call passes this gate. An empty
// transcription while a question is open is unheard; the clock keeps running.
public actor ConfirmationGate: FrameProcessor {

    /// `token` lets a delivery resuming after an `await` check that `pending` has not moved on.
    private struct Pending: Sendable, Equatable {
        /// Separate cases so that only `.dispatch` and `.comprehension` can release a DispatchFrame.
        enum Subject: Sendable, Equatable {
            case dispatch(DispatchKind)
            case consent(id: String)
            case comprehension(ComprehensionCheckState)
        }

        let subject: Subject
        let brief: String
        let token: UUID
        let metadata: DispatchMetadata
        let prompt: ConfirmationPrompt?
        init(brief: String, subject: Subject, metadata: DispatchMetadata = .none,
             prompt: ConfirmationPrompt? = nil) {
            self.brief = brief
            self.subject = subject
            self.token = UUID()
            self.metadata = metadata
            self.prompt = prompt
        }

        /// A permission question is owned by its request id, because the board and the notification cancel speech by request id.
        var speechOwner: String {
            if case let .consent(id) = subject { return id }
            return token.uuidString
        }
    }

    /// Captured when the dispatch was decided, because the turn's fields move on while a check is open.
    private struct HeldDispatch: Sendable, Equatable {
        let brief: String
        let kind: DispatchKind
        /// An `.agentDecides` release stays unasked even after a comprehension question.
        let askedFirst: Bool
        let metadata: DispatchMetadata
    }

    private struct AskRequest: Sendable {
        let brief: String
        let kind: DispatchKind
        let understood: String
        let metadata: DispatchMetadata
    }

    /// Read once from the tool call and carried unchanged, because the turn's state moves on while a question is open.
    private struct DispatchMetadata: Sendable, Equatable {
        let operationID: UUID?
        let originIslandID: String?
        let subjectIslandID: String?
        let subjectBlockID: String?
        let reader: String?
        let form: DispatchForm?
        let said: String?
        let intent: DispatchIntent?
        let backgroundRoute: BackgroundRoutePreference?
        var utterance: String? = nil
        var heldRequest: String? = nil
        var taskProposal: TaskProposal? = nil
        var review: BriefReviewSignals? = nil
        var presentation: JevAnswers.Presentation? = nil
        var usesNotepad = false
        var notepadOutput = false
        var iterations = 1

        static let none = DispatchMetadata(
            operationID: nil,
            originIslandID: nil, subjectIslandID: nil, subjectBlockID: nil,
            reader: nil, form: nil, said: nil, intent: nil, backgroundRoute: nil)
    }

    private struct ComprehensionCheckState: Sendable, Equatable {
        let dispatch: HeldDispatch
        let gap: ComprehensionGap
        let evidence: String
        let question: String
        let remaining: [String]
        let missing: String?
    }

    private static func understandingSentence(_ understood: String) -> String? {
        let trimmed = understood.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return terminated(trimmed)
    }

    /// PocketTTS re-punctuates; a doubled terminator is audible.
    private static func terminated(_ text: String) -> String {
        let last = text.last
        return last == "." || last == "!" || last == "?" ? text : text + "."
    }

    /// Asks for a phrase ("yes go ahead"), not a word: one-word replies often produce no ASR partial.
    public static func spokenRequest(
        for brief: String,
        understood: String = "",
        verb: LookupVerb? = nil
    ) -> String {
        let trimmedBrief = brief.trimmingCharacters(in: .whitespacesAndNewlines)
        var lead: [String] = []

        // Codex is named because handing work to another vendor is a different thing to agree to.
        if let departure = verb.flatMap({ HarnessRoster.current.departureSentence(for: $0) }) {
            lead.append(departure)
        }

        let understanding = understandingSentence(understood)
        if let understanding { lead.append(understanding) }

        // Keys off the restatement, not `lead`: the Codex sentence names who, never what.
        let question = understanding == nil && !trimmedBrief.isEmpty
            ? "Shall I go ahead? \(terminated(trimmedBrief))"
            : "Shall I go ahead?"

        return (lead + [question, "Say yes go ahead, or no stop."]).joined(separator: " ")
    }

    public static let unheardTimeoutSentence = "I didn't catch an answer, so I've dropped that."

    public static let consentReprompt = "I didn't catch that — yes or no?"

    // MARK: - Speech while a question is open

    public static let unrelatedAcknowledgement = "I'll get to that. First: shall I go ahead?"

    public static let unrelatedAcknowledgementConsent = "I'll get to that. First: yes or no?"

    public static let unclearReprompt = "Sorry, was that a yes or a no?"

    public static let unclearGiveUpSentence = "I still couldn't tell — I've left that one."

    public static let staleUnrelatedSentence =
        "I didn't get back to what you asked me before — say it again if you still want it."

    /// The longest question window (permission, 45 s); older held requests are stale.
    static let unrelatedQueueMaxAge: TimeInterval = 45

    private let classifier: any ConfirmationClassifying
    /// Fixed for the pipeline's life, so a brief is never asked under one policy and resolved under another.
    private let policy: DispatchPolicy
    /// Starts after the question has finished playing; it is the person's answer window.
    private let timeoutSeconds: TimeInterval
    private let onConfirmationTimeout: (@Sendable (ConfirmationPrompt,
                                                   @escaping @Sendable (ConfirmationDecision) async -> Void) async -> Void)?
    private let consentClassifier: (any PermissionClassifying)?
    /// A fallback clock only: `ConsentCoordinator` owns the minute and reports the outcome.
    private let consentTimeoutSeconds: TimeInterval
    private let onConsentReply: (@Sendable (String, ConsentVoiceOutcome) async -> ConsentReplyAction)?
    private let openSpokenConsent: (@Sendable () async -> ConsentQuestionFrame?)?

    // MARK: The explain-it-back check

    /// `nil` means no check ever runs; the dispatch confirmation has already guarded the action.
    private let comprehensionTrigger: (any ComprehensionTriggering)?
    /// Required together with `comprehensionTrigger`; without both, the check is skipped.
    private let comprehensionGrader: (any ComprehensionGrading)?
    private let renderRouter: (any RenderRouting)?
    /// Read when the check opens, so the question is built from the current conversation.
    private let comprehensionEvidence: (@Sendable () async -> String)?
    private let comprehensionPrior: (@Sendable () async -> ComprehensionCheck.Prior?)?
    private let recordSignal: (@Sendable (ComprehensionSignal, Anchor) throws -> Void)?
    private let sketchPlan: (@Sendable () -> DrawnPlan?)?
    private let sessionID: String
    /// Longer than a dispatch confirmation: the answer is an explanation, not "yes".
    private let comprehensionTimeoutSeconds: TimeInterval
    /// Bound on waiting for the question-played report before the answer clock starts anyway.
    private let spokenCeilingSeconds: TimeInterval
    private let trace: @Sendable (String) -> Void
    /// Local tool rejections bypass `AssistantContextAggregator`, so the gate records them itself.
    private let history: (any ConversationHistoryReading)?

    private let sleep: @Sendable (TimeInterval) async -> Void
    private let now: @Sendable () -> Date

    private var pending: Pending?

    /// While true, `AssistantContextAggregator` does not answer an empty transcript; this gate owns that silence.
    public var hasPendingQuestion: Bool { pending != nil }

    /// A `true` for the open consent is a claim; the gate reads exactly the turns it claimed.
    public func claimsNextTurn() async -> Bool {
        if pending != nil { return true }
        guard let open = openConsent else { return await claimOpenSpokenConsent() }
        guard open.listening else { return false }
        guard now() < open.expiresAt else {
            gateTrace("consent \(open.id) past its minute — the voice lane lets go")
            openConsent = nil
            return false
        }
        claimedTurns += 1
        return true
    }

    private func claimOpenSpokenConsent() async -> Bool {
        guard consentClassifier != nil, let openSpokenConsent,
              let question = await openSpokenConsent(), let expiresAt = question.expiresAt else { return false }
        // Other frames ran during the hop to the coordinator.
        guard pending == nil, openConsent == nil else { return pending != nil }
        guard now() < expiresAt else { return false }
        openConsent = OpenConsent(id: question.consentID, question: question.question,
                                  expiresAt: expiresAt, listening: true)
        claimedTurns += 1
        gateTrace("consent \(question.consentID) open but not held — this turn is read as its answer")
        return true
    }

    /// An unrelated reply leaves the consent open until its minute runs out.
    private struct OpenConsent {
        let id: String
        let question: String
        let expiresAt: Date
        var listening: Bool
    }

    private var openConsent: OpenConsent?
    private var claimedTurns = 0
    private var consentExpiresAt = Date.distantFuture

    /// One agent per turn; the voice model's own `send_to_session` on such a turn is ignored.
    private var planSentWork: [UUID] = []
    private static let planSentWorkKept = 32

    /// The request that caused the tool call can arrive after it, so only a transcript after `UserStoppedSpeakingFrame` is an answer.
    private var heardSinceAsking = false

    private var pendingOpenedAt = Date()
    private var pendingTimeout: TimeInterval = 0

    private var answerClockArmed = false
    private var answerClockStartedAt: Date?
    private var ceilingTask: Task<Void, Never>?
    private var pendingPush: Push?

    /// Per box. Separate from `emptyPermissionReplies`, which drives behaviour; this one only feeds the log.
    private var unheardReplies = 0

    private var unclearReplies = 0

    /// One, not a queue: the first request is the one Canvas said it would get to. Held on the node, not on `Pending`.
    private struct QueuedUtterance: Sendable {
        let text: String
        let source: Decide.TurnSource
        let at: Date
    }
    private var queuedUnrelated: QueuedUtterance?

    /// The planned turn, for its record's origin island; cleared when the next turn starts.
    private var plannedTurn: UUID?
    private var turnModelReviewAsked: Bool?

    /// Trace only: `answered=direct` must not be written for a turn whose reply proposed a dispatch.
    private var anchorOutcomeClaimed = false

    /// Prefixed `gate:` so one grep reads a whole exchange.
    private func gateTrace(_ message: String) { trace("gate: \(message)") }

    /// The anchor is passed in because a held brief can be released after these fields describe a different turn.
    private func traceAnchor(islandID: String?, blockID: String?, answered: String) {
        guard let islandID else { return }
        gateTrace("anchor: island=\(islandID) block=\(blockID ?? "none") answered=\(answered)")
    }

    /// Called by every opener.
    private func noteOpened(_ box: Pending, timeout: TimeInterval) {
        pendingOpenedAt = now()
        pendingTimeout = timeout
        unheardReplies = 0
        unclearReplies = 0
        clearPendingClock()
        answerClockArmed = true
        answerClockStartedAt = pendingOpenedAt
        gateTrace("open kind=\(Self.describe(box.subject)) "
                  + "timeout=\(Self.seconds(timeout)) s brief=\(Self.head(box.brief))")
    }

    private static func seconds(_ value: TimeInterval) -> String {
        String(format: "%.1f", value)
    }

    private static func head(_ text: String) -> String {
        String(text.prefix(80))
    }

    private static func describe(_ subject: Pending.Subject) -> String {
        switch subject {
        case let .dispatch(kind): return describe(kind)
        case .consent: return "consent"
        case .comprehension: return "comprehension"
        }
    }

    private static func describe(_ kind: DispatchKind) -> String {
        switch kind {
        case .work: return "dispatch(work)"
        case let .lookup(verb): return "dispatch(lookup \(verb.rawValue))"
        }
    }

    private static func describe(_ decision: ConfirmationDecision) -> String {
        switch decision {
        case .confirm: return "confirm"
        case .amend: return "amend"
        case .cancel: return "cancel"
        case .unrelated: return "unrelated"
        case .unclear: return "unclear"
        }
    }

    private static func describe(_ answer: PermissionAnswer) -> String {
        switch answer {
        case .allow: return "allow"
        case .allowAll: return "allow all"
        case .deny: return "deny"
        }
    }

    private static func describe(_ grade: ComprehensionGrade) -> String {
        switch grade {
        case .passed: return "passed"
        case let .failed(missing): return "failed(\(missing))"
        case .disputed: return "disputed"
        }
    }

    public init(
        classifier: any ConfirmationClassifying,
        policy: DispatchPolicy = .confirmWrites,
        timeoutSeconds: TimeInterval = 12,
        onConfirmationTimeout: (@Sendable (ConfirmationPrompt,
                                            @escaping @Sendable (ConfirmationDecision) async -> Void) async -> Void)? = nil,
        consentClassifier: (any PermissionClassifying)? = nil,
        consentTimeoutSeconds: TimeInterval = 60,
        onConsentReply: (@Sendable (String, ConsentVoiceOutcome) async -> ConsentReplyAction)? = nil,
        openSpokenConsent: (@Sendable () async -> ConsentQuestionFrame?)? = nil,
        comprehensionTrigger: (any ComprehensionTriggering)? = nil,
        comprehensionGrader: (any ComprehensionGrading)? = nil,
        renderRouter: (any RenderRouting)? = nil,
        comprehensionEvidence: (@Sendable () async -> String)? = nil,
        comprehensionPrior: (@Sendable () async -> ComprehensionCheck.Prior?)? = nil,
        recordSignal: (@Sendable (ComprehensionSignal, Anchor) throws -> Void)? = nil,
        sketchPlan: (@Sendable () -> DrawnPlan?)? = nil,
        sessionID: String = "",
        comprehensionTimeoutSeconds: TimeInterval = 30,
        spokenCeilingSeconds: TimeInterval = 60,
        history: (any ConversationHistoryReading)? = nil,
        trace: @escaping @Sendable (String) -> Void = { Trace.line($0) },
        // Injected so tests do not wait on a real 45 s.
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = { seconds in
            guard seconds > 0 else { return }
            try? await sleepWithoutStalling(seconds: seconds)
        }
    ) {
        self.classifier = classifier
        self.policy = policy
        self.timeoutSeconds = timeoutSeconds
        self.onConfirmationTimeout = onConfirmationTimeout
        self.consentClassifier = consentClassifier
        self.consentTimeoutSeconds = consentTimeoutSeconds
        self.onConsentReply = onConsentReply
        self.openSpokenConsent = openSpokenConsent
        self.comprehensionTrigger = comprehensionTrigger
        self.comprehensionGrader = comprehensionGrader
        self.renderRouter = renderRouter
        self.comprehensionEvidence = comprehensionEvidence
        self.comprehensionPrior = comprehensionPrior
        self.recordSignal = recordSignal
        self.sketchPlan = sketchPlan
        self.sessionID = sessionID
        self.comprehensionTimeoutSeconds = comprehensionTimeoutSeconds
        self.spokenCeilingSeconds = spokenCeilingSeconds
        self.history = history
        self.trace = trace
        self.now = now
        self.sleep = sleep
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        // Before the `pending` guard: a ToolCallFrame does not say which turn produced it.
        if frame is UserTurnFrame {
            plannedTurn = nil
            anchorOutcomeClaimed = false
            turnModelReviewAsked = nil
        }
        if let planned = frame as? TurnPlanFrame, !planned.held, planned.turnID != nil {
            plannedTurn = planned.turnID
            turnModelReviewAsked = planned.plan.modelDispatchReviewAsked
        }
        if frame is UserStoppedSpeakingFrame {
            plannedTurn = nil
            anchorOutcomeClaimed = false
        }

        // Never consumed: every node downstream still needs this frame.
        if frame is LLMResponseEndFrame {
            if openConsent?.listening == false {
                openConsent?.listening = true
                gateTrace("consent \(openConsent?.id ?? "") listening again after the turn")
            }
            if !anchorOutcomeClaimed {
                anchorOutcomeClaimed = true
                let origin = plannedTurn.flatMap(TurnRecords.record(for:))?.run.originIsland
                traceAnchor(islandID: origin?.surface, blockID: origin?.part, answered: "direct")
            }
        }

        if let question = frame as? ConsentQuestionFrame {
            return await openConsent(question, push: push)
        }
        if let withdrawn = frame as? ConsentWithdrawnFrame {
            if openConsent?.id == withdrawn.consentID {
                openConsent = nil
                gateTrace("open consent \(withdrawn.consentID) settled elsewhere — the voice lane lets go")
            }
            if let box = pending, case let .consent(id) = box.subject, id == withdrawn.consentID {
                pending = nil
                clearPendingClock()
                gateTrace("consent question withdrawn id=\(id)")
                await push(SpeechCancelFrame(owner: box.speechOwner))
                await flushQueuedUnrelated(push: push)
            }
            return .consumed
        }

        // The one brief tool. A second proposal while one is open is handled inside `open`.
        if let toolCall = frame as? ToolCallFrame, toolCall.name == VoiceTool.sendToSession.name {
            // One agent per turn. A plan-built input always carries its proposal; the voice model's own call has none.
            if let operation = toolCall.operationID {
                if TaskEvent.proposal(in: toolCall.input) != nil {
                    if !planSentWork.contains(operation) {
                        planSentWork.append(operation)
                        if planSentWork.count > Self.planSentWorkKept { planSentWork.removeFirst() }
                    }
                } else if planSentWork.contains(operation) {
                    trace("voice send ignored: plan already sent work op=\(operation)")
                    return .consumed
                }
            }
            return await open(toolCall, kind: .lookup(VoiceTool.verb(in: toolCall.input)), push: push)
        }

        // Cancellation never opens a confirmation and cannot mint a dispatch.
        if let toolCall = frame as? ToolCallFrame, toolCall.name == VoiceTool.cancelBackgroundTask.name {
            await push(BackgroundTaskCancellationFrame(target: toolCall.input["task"] ?? "",
                                                       operationID: toolCall.operationID))
            return .consumed
        }

        // Opens no confirmation and mints no dispatch. Decide decided the task and its route; the turn record carries them.
        if let toolCall = frame as? ToolCallFrame, toolCall.name == VoiceTool.rerouteBackgroundTask.name {
            let run = toolCall.operationID.flatMap(TurnRecords.record(for:))?.run
            await push(BackgroundTaskRerouteFrame(
                task: run?.taskID, route: run?.route ?? BackgroundRoutePreference(),
                operationID: toolCall.operationID))
            return .consumed
        }

        if let toolCall = frame as? ToolCallFrame, toolCall.name == VoiceTool.openBrowserTab.name {
            await push(BrowserTabOpenFrame(site: toolCall.input[VoiceTool.browserURLKey] ?? ""))
            return .consumed
        }

        if frame is TranscriptionFrame || frame is UserTurnFrame, claimedTurns > 0 {
            claimedTurns -= 1
            if pending == nil {
                await readClaimedTurn(frame, push: push)
                return .consumed
            }
        }

        // The staleness guarded against is a later call resuming after its own `await`.
        guard let box = pending else { return .pass }

        // Matched on this gate's owner. A cut question starts the clock too.
        if let played = frame as? UtterancePlayedFrame {
            let playback = played.playback
            guard playback.owner == box.speechOwner else { return .pass }
            let how = playback.isComplete
                ? "played to completion (\(playback.framesPlayed)/\(playback.framesGenerated) frames)"
                : "cut at \(playback.framesPlayed)/\(playback.framesGenerated) frames"
            if answerClockArmed {
                gateTrace("question #\(playback.id) \(how)")
            } else {
                gateTrace("question #\(playback.id) \(how) — answer clock started, "
                          + "\(Self.seconds(pendingTimeout)) s")
                startAnswerClock(for: box)
            }
            return .pass
        }

        if frame is UserStoppedSpeakingFrame {
            heardSinceAsking = true
            return .pass
        }

        if let userTurn = frame as? UserTurnFrame {
            // A click is not behind `heardSinceAsking`: it cannot arrive late. A spoken UserTurnFrame can, so it takes the transcript's rule.
            if userTurn.source == .speech, !heardSinceAsking { return .consumed }
            await classify(userTurn.text, source: userTurn.source, box: box, push: push)
            return .consumed
        }

        if let transcription = frame as? TranscriptionFrame {
            // The turn's own words arriving behind the tool call they produced; consumed, not answered.
            guard heardSinceAsking else { return .consumed }
            await classify(transcription.text, source: .speech, box: box, push: push)
            return .consumed
        }

        if let outcome = frame as? OutcomeFrame {
            return await handleOutcomeWhilePending(outcome, box: box, push: push)
        }

        if frame is StateFrame {
            // Only ASRProcessor's whitespace-only `.listening` push reaches here; suppressed while a brief is held.
            return .consumed
        }

        return .pass
    }

    /// Discards an unspoken confirmation question. An authorized dispatch never waits here.
    public func interrupted(push: Push) async {
        // A held request is dropped silently on a barge-in.
        if let queued = queuedUnrelated {
            queuedUnrelated = nil
            gateTrace("held request discarded by interruption: \"\(Self.head(queued.text))\"")
        }

        if openConsent?.listening == false { openConsent?.listening = true }

        guard let box = pending else { return }
        pending = nil
        clearPendingClock()
        gateTrace("discarded by interruption kind=\(Self.describe(box.subject))")
        if case let .consent(id) = box.subject {
            _ = await onConsentReply?(id, .unanswered(reason: "the conversation was interrupted"))
        }
        // No OutcomeFrame here: `TraceProcessor.interrupted` already owns `.abandoned` (one outcome per turn).
    }

    // MARK: - Opening

    private func open(_ toolCall: ToolCallFrame, kind: DispatchKind, push: Push) async -> FrameDisposition {
        guard pending == nil else {
            // A second proposal never supersedes the one being asked about; it is dropped.
            return .consumed
        }

        let brief = toolCall.input["brief"] ?? ""
        // Empty means fall back, never an error: refusing to ask would disable dispatch whenever a model skips the field.
        let understood = toolCall.input["understood"] ?? ""
        // Read with the tool call and carried: a held brief can resolve turns later.
        let origin = toolCall.operationID.flatMap(TurnRecords.record(for:))?.run.originIsland
        let reader = Self.trimmedOrNil(toolCall.input[VoiceTool.readerKey])
        // An unrecognised form is dropped, not refused, so the brief still goes out.
        let form = Self.trimmedOrNil(toolCall.input[VoiceTool.formKey])
            .flatMap { DispatchForm(rawValue: $0.lowercased()) }
        let said = Self.trimmedOrNil(toolCall.input[VoiceTool.saidKey])
        // Absent or unrecognised is nil, and nil takes the floor.
        let intent = Self.trimmedOrNil(toolCall.input[VoiceTool.intentKey])
            .flatMap { DispatchIntent(rawValue: $0.lowercased()) }
        let backgroundRoute = VoiceTool.backgroundRoute(in: toolCall.input)
        let metadata = DispatchMetadata(
            operationID: toolCall.operationID,
            originIslandID: origin?.surface,
            subjectIslandID: origin?.surface, subjectBlockID: origin?.part,
            reader: reader, form: form, said: said, intent: intent,
            backgroundRoute: backgroundRoute,
            utterance: Self.trimmedOrNil(toolCall.input[VoiceTool.dispatchUtteranceKey])
                ?? Self.trimmedOrNil(toolCall.userUtterance),
            heldRequest: Self.trimmedOrNil(toolCall.input[VoiceTool.heldRequestKey]),
            taskProposal: TaskEvent.proposal(in: toolCall.input),
            review: BriefReviewSignals(input: toolCall.input)
                ?? turnModelReviewAsked.map { BriefReviewSignals.rankedTurn(asked: $0) },
            presentation: toolCall.presentation,
            usesNotepad: toolCall.input[VoiceTool.briefUsesNotepadKey] == "true",
            notepadOutput: toolCall.input[VoiceTool.notepadOutputKey] == "true",
            iterations: VoiceTool.iterations(in: toolCall.input))
        // The reply ending must not write `answered=direct` over a brief still being asked about.
        anchorOutcomeClaimed = true

        // Only `confirmEverything` holds a dispatch. A confirm or refine of running work is never asked about.
        let isTaskEvent = metadata.taskProposal.map { $0 == .confirm || $0 == .refine } ?? false
        if policy != .confirmEverything || isTaskEvent {
            let held = HeldDispatch(brief: brief, kind: kind, askedFirst: false,
                                    metadata: metadata)
            await releaseWork(held, push: push)
            return .consumed
        }

        if let op = metadata.operationID, HandOffLine.release(op) {
            Trace.line("lookup dispatch op=\(op) hand-off released: held for confirmation")
        }
        let request = AskRequest(brief: brief, kind: kind, understood: understood,
                                 metadata: metadata)
        return await askForConfirmation(request, push: push)
    }

    @discardableResult
    private func askForConfirmation(_ request: AskRequest, push: Push) async -> FrameDisposition {
        // The second proposal is dropped, never the one already being asked about.
        guard pending == nil else { return .consumed }

        let brief = request.brief
        let kind = request.kind
        let understood = request.understood
        let box = Pending(brief: brief, subject: .dispatch(kind),
                          metadata: request.metadata,
                          prompt: ConfirmationPrompt(brief: brief, understood: understood))
        pending = box
        heardSinceAsking = false
        noteOpened(box, timeout: timeoutSeconds)

        // First: the chunker flushes on this frame, so the model's words are spoken before the question.
        await push(ConfirmationRequestFrame(brief: brief, understood: understood))

        // `isMidSentence: false` stops PocketTTS re-punctuating the question.
        let question = Self.spokenRequest(
            for: brief,
            understood: understood,
            verb: kind.lookupVerb
        )
        await push(TTSTextFrame(chunk: SpeechChunk(text: question, isMidSentence: false),
                                owner: box.speechOwner))
        gateTrace("asked \"\(Self.head(question))\"")

        // The clock starts when the question has been spoken (`UtterancePlayedFrame`).
        deferAnswerClock(for: box, push: push)
        return .consumed
    }

    // MARK: - Opening a consent question

    /// No ConfirmationRequestFrame here: that frame puts the panel into `.confirming(brief)`, and this is not a brief.
    private func openConsent(_ question: ConsentQuestionFrame, push: Push) async -> FrameDisposition {
        guard consentClassifier != nil else {
            _ = await onConsentReply?(question.consentID, .unanswered(reason: "there is no way to hear an answer"))
            return .consumed
        }
        guard pending == nil else {
            _ = await onConsentReply?(question.consentID,
                                      .unanswered(reason: "Bicycle was already asking about something else"))
            return .consumed
        }

        var timeout = consentTimeoutSeconds
        if let expiresAt = question.expiresAt {
            let left = expiresAt.timeIntervalSince(now())
            guard left > 0 else {
                gateTrace("consent \(question.consentID) past its minute — not armed")
                return .consumed
            }
            timeout = min(timeout, left)
        }

        let box = Pending(brief: question.question, subject: .consent(id: question.consentID))
        pending = box
        heardSinceAsking = false
        emptyConsentReplies = 0
        consentExpiresAt = now().addingTimeInterval(timeout)
        noteOpened(box, timeout: timeout)
        if question.speak {
            await push(TTSTextFrame(chunk: SpeechChunk(text: question.question, isMidSentence: false),
                                    owner: box.speechOwner))
            gateTrace("asked \"\(Self.head(question.question))\"")
        } else {
            gateTrace("listening for \"\(Self.head(question.question))\" (said by the event path)")
        }
        scheduleConsentTimeout(for: box, after: timeout)
        return .consumed
    }

    private var emptyConsentReplies = 0

    /// Once: ask again, shorter. Twice: leave it to the other surfaces. The clock is never restarted.
    private func unheardConsentReply(box: Pending, id: String, push: Push) async {
        emptyConsentReplies += 1
        guard emptyConsentReplies > 1 else {
            await push(TTSTextFrame(chunk: SpeechChunk(text: Self.consentReprompt,
                                                       isMidSentence: false),
                                    owner: box.speechOwner))
            return
        }
        guard pending == box else { return }
        pending = nil
        _ = await onConsentReply?(id, .unanswered(reason: "nothing could be made out, twice"))
        await flushQueuedUnrelated(push: push)
    }

    private func scheduleConsentTimeout(for box: Pending, after seconds: TimeInterval) {
        Task { [weak self, sleep] in
            await sleep(seconds)
            await self?.consentTimedOut(box, after: seconds)
        }
    }

    /// Reports nothing: `ConsentCoordinator` owns the minute and says the no once.
    private func consentTimedOut(_ box: Pending, after seconds: TimeInterval) async {
        guard pending == box else { return }
        gateTrace("consent question released after \(Self.seconds(seconds)) s — "
                  + "the coordinator owns the answer")
        pending = nil
    }

    /// A classifier that throws is `.unanswered`, never a no.
    private func classifyConsent(_ reply: String, source: Decide.TurnSource, box: Pending, id: String,
                                 push: Push) async {
        guard let consentClassifier else { return }
        let outcome: ConsentVoiceOutcome
        do {
            switch try await consentClassifier.classify(question: box.brief, reply: reply) {
            case let .answer(answer):
                gateTrace("reply \"\(Self.head(reply))\" → \(Self.describe(answer))")
                outcome = .answered(answer)
            case .conditional:
                gateTrace("reply \"\(Self.head(reply))\" → conditional")
                outcome = .conditional(reply)
            case .unrelated:
                gateTrace("reply \"\(Self.head(reply))\" → unrelated")
                outcome = .unrelated(reply)
            case .unclear:
                gateTrace("reply \"\(Self.head(reply))\" → unclear")
                await unclearConsentReply(box: box, id: id, push: push)
                return
            }
        } catch {
            gateTrace("consent classifier failed — \(error.localizedDescription)")
            outcome = .unanswered(reason: "the reply could not be read: \(error.localizedDescription)")
        }
        guard pending == box else { return }
        let action = await onConsentReply?(id, outcome) ?? .close
        guard pending == box else { return }
        switch action {
        case .close:
            pending = nil
            clearPendingClock()
            if case .unanswered = outcome {} else {
                await push(SpeechCancelFrame(owner: box.speechOwner))
            }
            await flushQueuedUnrelated(push: push)
        case .handOnTurn:
            // Clear the gate first: a turn pushed while a question is open comes straight back here.
            pending = nil
            clearPendingClock()
            openConsent = OpenConsent(id: id, question: box.brief, expiresAt: consentExpiresAt, listening: false)
            gateTrace("unrelated reply handed on as a turn: \"\(Self.head(reply))\"")
            await flushQueuedUnrelated(push: push)
            await push(UserTurnFrame(text: reply, context: nil, source: source), .upstream)
        case .keepOpen:
            await noteUnrelated(reply, source: source, box: box, push: push)
        }
    }

    /// Gives up to `.unanswered`, not a no: an unreadable answer must not decide the question.
    private func unclearConsentReply(box: Pending, id: String, push: Push) async {
        unclearReplies += 1
        guard unclearReplies > 1 else {
            await push(TTSTextFrame(chunk: SpeechChunk(text: Self.unclearReprompt,
                                                       isMidSentence: false),
                                    owner: box.speechOwner))
            return
        }
        guard pending == box else { return }
        pending = nil
        clearPendingClock()
        _ = await onConsentReply?(id, .unanswered(reason: "the answer could not be read, twice"))
        await flushQueuedUnrelated(push: push)
    }

    /// An answer or a conditional yes goes to the coordinator; anything else is handed on as an ordinary turn, never swallowed.
    private func readClaimedTurn(_ frame: any Frame, push: Push) async {
        let text: String
        let readable: Bool
        let turn: UserTurnFrame
        if let transcription = frame as? TranscriptionFrame {
            text = transcription.text
            readable = true
            turn = UserTurnFrame(text: text, context: nil, source: .speech, operationID: transcription.operationID)
        } else if let userTurn = frame as? UserTurnFrame {
            text = userTurn.text
            readable = userTurn.source != .click && userTurn.context == nil
            turn = userTurn
        } else {
            return
        }
        guard let open = openConsent, open.listening, now() < open.expiresAt else {
            if let open = openConsent, now() >= open.expiresAt { openConsent = nil }
            await handOnClaimed(turn, why: "the consent is no longer open", push: push)
            return
        }
        guard readable, let consentClassifier else {
            await handOnClaimed(turn, why: "not a reply", push: push)
            return
        }
        let outcome: ConsentVoiceOutcome
        do {
            switch try await consentClassifier.classify(question: open.question, reply: text) {
            case let .answer(answer):
                gateTrace("open consent reply \"\(Self.head(text))\" → \(Self.describe(answer))")
                outcome = .answered(answer)
            case .conditional:
                outcome = .conditional(text)
            case .unrelated:
                outcome = .unrelated(text)
            case .unclear:
                await handOnClaimed(turn, why: "unclear", push: push)
                return
            }
        } catch {
            await handOnClaimed(turn, why: "classifier failed — \(error.localizedDescription)", push: push)
            return
        }
        guard openConsent?.id == open.id else {
            await handOnClaimed(turn, why: "settled elsewhere while it was read", push: push)
            return
        }
        switch await onConsentReply?(open.id, outcome) ?? .close {
        case .close:
            if openConsent?.id == open.id { openConsent = nil }
        case .handOnTurn, .keepOpen:
            await handOnClaimed(turn, why: "unrelated", push: push)
        }
    }

    private func handOnClaimed(_ turn: UserTurnFrame, why: String, push: Push) async {
        openConsent?.listening = false
        gateTrace("claimed turn handed on (\(why)): \"\(Self.head(turn.text))\"")
        await push(turn, .upstream)
    }

    // MARK: - The reply

    private func classify(_ reply: String, source: Decide.TurnSource, box: Pending, push: Push) async {
        if case let .consent(id) = box.subject {
            await classifyConsent(reply, source: source, box: box, id: id, push: push)
            return
        }
        if case let .comprehension(state) = box.subject {
            await gradeComprehension(reply, state: state, box: box, push: push)
            return
        }
        guard case let .dispatch(kind) = box.subject else { return }

        let decision: ConfirmationDecision
        do {
            // The only `await` here; `resolve` re-checks `box` against `pending` afterwards.
            decision = try await classifier.classify(brief: box.brief, reply: reply)
        } catch {
            gateTrace("confirmation classifier failed — \(error.localizedDescription)")
            await resolve(box, push: push) {
                await push(OutcomeFrame(outcome: .failed(
                    "Could not classify the reply: \(error.localizedDescription)"
                )))
            }
            return
        }
        gateTrace("reply \"\(Self.head(reply))\" → \(Self.describe(decision))")

        // Handled here, not in `resolveDispatch`: its other caller is the timeout window, and a non-answer must not become a decision.
        switch decision {
        case .unrelated:
            await noteUnrelated(reply, source: source, box: box, push: push)
            return
        case .unclear:
            await noteUnclear(box: box, push: push)
            return
        case .confirm, .amend, .cancel:
            break
        }

        await resolveDispatch(decision, box: box, kind: kind, push: push)
    }

    /// Shared by the spoken classifier and the native timeout window.
    private func resolveDispatch(_ decision: ConfirmationDecision, box: Pending,
                                 kind: DispatchKind, push: Push) async {
        switch decision {
        case .confirm:
            await resolve(box, push: push) {
                await self.releaseWork(HeldDispatch(brief: box.brief, kind: kind, askedFirst: true,
                                                    metadata: box.metadata),
                                       push: push)
            }
        case let .amend(revisedBrief):
            // The revision is now the request, so the brief composer reads it as the person's words.
            var amended = box.metadata
            amended.utterance = revisedBrief
            amended.heldRequest = nil
            await resolve(box, push: push) {
                await self.releaseWork(HeldDispatch(brief: revisedBrief, kind: kind, askedFirst: true,
                                                    metadata: amended),
                                       push: push)
            }
        case .cancel:
            // `.cancelled`, not `.internal`: the person said no.
            await resolve(box, push: push) { await push(OutcomeFrame(outcome: .abandoned(.cancelled))) }
        case .unrelated, .unclear:
            // Stated, not defaulted, so a new caller cannot drop a brief on a reply that decided nothing.
            gateTrace("\(Self.describe(decision)) is not a decision the window can make — ignored")
        }
    }

    // MARK: - Speech while a question is open

    /// Leaves the box untouched: `pending` stays, the clock keeps running, and the sentence is held.
    private func noteUnrelated(_ reply: String, source: Decide.TurnSource, box: Pending, push: Push) async {
        if let already = queuedUnrelated {
            gateTrace("a second unrelated reply while pending — keeping \"\(Self.head(already.text))\", "
                      + "dropping \"\(Self.head(reply))\"")
        } else {
            queuedUnrelated = QueuedUtterance(text: reply, source: source, at: now())
            gateTrace("unrelated reply held until the question closes: \"\(Self.head(reply))\"")
        }
        let line: String
        if case .consent = box.subject {
            line = Self.unrelatedAcknowledgementConsent
        } else {
            line = Self.unrelatedAcknowledgement
        }
        await push(TTSTextFrame(chunk: SpeechChunk(text: line, isMidSentence: false),
                                owner: box.speechOwner))
    }

    /// Never confirms: a misread dispatch cannot be taken back.
    private func noteUnclear(box: Pending, push: Push) async {
        unclearReplies += 1
        guard unclearReplies > 1 else {
            gateTrace("reply unreadable — asked again once")
            await push(TTSTextFrame(chunk: SpeechChunk(text: Self.unclearReprompt,
                                                       isMidSentence: false),
                                    owner: box.speechOwner))
            return
        }
        gateTrace("reply unreadable twice — the held work is dropped")
        await resolve(box, push: push) {
            await push(TTSTextFrame(chunk: SpeechChunk(text: Self.unclearGiveUpSentence,
                                                       isMidSentence: false)))
            await push(OutcomeFrame(outcome: .abandoned(
                .internal("I couldn't make out the answer twice, so I dropped it")
            )))
        }
    }

    /// Pushed upstream as a UserTurnFrame, which `UserContextAggregator` consumes; a transcript would also reach `AnchoredTurnProcessor` and make a second turn.
    private func flushQueuedUnrelated(push: Push) async {
        guard let queued = queuedUnrelated else { return }
        queuedUnrelated = nil
        let waited = now().timeIntervalSince(queued.at)
        guard waited <= Self.unrelatedQueueMaxAge else {
            gateTrace("held request dropped after \(Self.seconds(waited)) s: \"\(Self.head(queued.text))\"")
            await push(TTSTextFrame(chunk: SpeechChunk(text: Self.staleUnrelatedSentence,
                                                       isMidSentence: false)))
            return
        }
        gateTrace("held request handed back after \(Self.seconds(waited)) s: \"\(Self.head(queued.text))\"")
        await push(UserTurnFrame(text: queued.text, context: nil, source: queued.source), .upstream)
    }

    /// While a brief is held this gate owns the turn's outcome; other outcomes are swallowed, except a genuine failure, which is forwarded.
    private func handleOutcomeWhilePending(_ outcome: OutcomeFrame, box: Pending,
                                           push: Push) async -> FrameDisposition {
        if case .idle = outcome.outcome {
            unheardReplies += 1
            // The clock is the original one; a reply never restarts it.
            if let startedAt = answerClockStartedAt {
                gateTrace("reply unheard — empty transcript, clock at "
                          + "\(Self.seconds(Date().timeIntervalSince(startedAt))) s "
                          + "of \(Self.seconds(pendingTimeout)) s")
            } else {
                // The clock starts when the question has been spoken, not here.
                gateTrace("reply unheard — empty transcript, answer clock not started "
                          + "(question still playing, "
                          + "\(Self.seconds(Date().timeIntervalSince(pendingOpenedAt))) s since asked)")
            }
            if case let .consent(id) = box.subject {
                await unheardConsentReply(box: box, id: id, push: push)
            }
            // A comprehension question gets no re-ask; the original clock keeps running.
            return .consumed
        }
        pending = nil
        clearPendingClock()
        await flushQueuedUnrelated(push: push)
        return .pass
    }

    // MARK: - The comprehension check

    /// The one place a work dispatch leaves this node. Mint first; the check after it can only cost
    /// a question, never the work. A second DispatchFrame would run the work twice.
    private func releaseWork(_ held: HeldDispatch, push: Push) async {
        await mint(held, push: push)
        guard comprehensionTrigger != nil, comprehensionGrader != nil, renderRouter != nil else {
            return
        }
        await openComprehension(held, push: push)
    }

    /// The single mint. Keep `DispatchFrame(brief:` on one line: `DispatchSealTests` scans source text for construction sites.
    private func mint(_ held: HeldDispatch, push: Push) async {
        gateTrace("released kind=\(Self.describe(held.kind))")
        // A look-up held through a question leaves its anchor trace here.
        if case .lookup = held.kind {
            traceAnchor(islandID: held.metadata.subjectIslandID, blockID: held.metadata.subjectBlockID,
                        answered: "lookup")
        }
        // The board is context, never a second task: a stale drawing must not overwrite a new spoken request.
        let screenContext = Self.screenContext(sketchPlan?()) { plan in
            gateTrace("screen context: \(plan.nodes.count) node(s) captured")
        }
        let metadata = held.metadata
        await push(DispatchFrame(brief: held.brief, kind: held.kind, askedFirst: held.askedFirst,
                                 originIslandID: metadata.originIslandID,
                                 subjectIslandID: metadata.subjectIslandID,
                                 subjectBlockID: metadata.subjectBlockID,
                                 reader: metadata.reader, form: metadata.form, said: metadata.said,
                                 intent: metadata.intent, screenContext: screenContext,
                                 backgroundRoute: metadata.backgroundRoute,
                                 utterance: metadata.utterance, heldRequest: metadata.heldRequest,
                                 operationID: metadata.operationID,
                                 taskProposal: metadata.taskProposal, review: metadata.review,
                                 presentation: metadata.presentation, usesNotepad: metadata.usesNotepad,
                                 notepadOutput: metadata.notepadOutput,
                                 iterations: metadata.iterations))
    }

    static func trimmedOrNil(_ value: String?) -> String? {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// A reference snapshot, not a sealed instruction; the harness decides whether it bears on the request.
    static func screenContext(_ plan: DrawnPlan?,
                              note: (DrawnPlan) -> Void = { _ in }) -> String? {
        guard let plan, !plan.isEmpty else { return nil }
        note(plan)
        return plan.rendered()
    }

    /// Never mints: the dispatch already went out in `releaseWork`.
    private func openComprehension(_ held: HeldDispatch, push: Push) async {
        guard let comprehensionTrigger, let renderRouter else { return }
        let evidence = await comprehensionEvidence?() ?? ""
        let prior = await comprehensionPrior?()
        let verdict: ComprehensionTrigger
        do {
            verdict = try await comprehensionTrigger.check(brief: held.brief, evidence: evidence,
                                                           prior: prior)
        } catch {
            // Traced so a check that stopped firing is visible.
            trace("comprehension trigger failed, no check — \(error.localizedDescription)")
            return
        }
        guard case let .check(gap, questions) = verdict else {
            trace("comprehension gap=none")
            return
        }
        gateTrace("comprehension gap=\(gap.rawValue) questions=\(questions.count) source=trigger")

        // Channel before format, before a word is spoken. The router reads the two Settings switches.
        guard await renderRouter.channel(for: gap.rawValue, session: sessionID) == .voice else {
            return
        }

        let asked = questions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .prefix(ComprehensionCheck.maximumQuestions)
        guard let first = asked.first else {
            trace("comprehension gap=\(gap.rawValue) but no question was written, no check")
            return
        }

        // A second proposal may have taken the slot during the awaits above.
        guard pending == nil else { return }
        await ask(ComprehensionCheckState(dispatch: held, gap: gap, evidence: evidence,
                                          question: first, remaining: Array(asked.dropFirst()),
                                          missing: nil),
                  preamble: ComprehensionCheck.preamble(for: gap), push: push)
    }

    /// Only a TTSTextFrame is pushed: no ConfirmationRequestFrame, island or canvas write.
    private func ask(_ state: ComprehensionCheckState, preamble: String?, push: Push) async {
        let box = Pending(brief: state.question, subject: .comprehension(state))
        pending = box
        heardSinceAsking = false
        noteOpened(box, timeout: comprehensionTimeoutSeconds)
        let spoken = [preamble, state.question].compactMap { $0 }.joined(separator: " ")
        await push(TTSTextFrame(chunk: SpeechChunk(text: spoken, isMidSentence: false),
                                owner: box.speechOwner))
        gateTrace("asked \"\(Self.head(spoken))\"")
        scheduleTimeout(for: box, seconds: comprehensionTimeoutSeconds, push: push)
    }

    private func gradeComprehension(_ reply: String, state: ComprehensionCheckState,
                                    box: Pending, push: Push) async {
        guard let comprehensionGrader else { return }
        let grade: ComprehensionGrade
        do {
            grade = try await comprehensionGrader.grade(
                brief: state.dispatch.brief, question: state.question,
                evidence: state.evidence, reply: reply
            )
        } catch {
            // Hold and say so: a question was asked aloud, so a silent release would hide that the check did nothing.
            gateTrace("comprehension grader failed — \(error.localizedDescription)")
            gateTrace("held — the answer could not be graded")
            await resolve(box, push: push) {
                await push(TTSTextFrame(chunk: SpeechChunk(
                    text: ComprehensionCheck.couldNotCheckSentence, isMidSentence: false
                )))
                await push(OutcomeFrame(outcome: .failed(
                    "The comprehension check could not be graded: \(error.localizedDescription)"
                )))
            }
            return
        }

        // Re-checked before the signal is written: a discarded check must not leave a row.
        guard pending == box else { return }
        gateTrace("reply \"\(Self.head(reply))\" → \(Self.describe(grade))")

        switch grade {
        case .passed:
            record(.answered(correctly: true), for: state)
            guard let next = state.remaining.first else {
                // No mint: the dispatch already went out in `releaseWork`.
                await resolve(box, push: push) {}
                return
            }
            // No preamble on the second question: the first one promised it.
            await resolve(box, push: push) {
                await self.ask(ComprehensionCheckState(
                    dispatch: state.dispatch, gap: state.gap, evidence: state.evidence,
                    question: next, remaining: Array(state.remaining.dropFirst()), missing: nil
                ), preamble: nil, push: push)
            }

        case let .failed(missing):
            record(.answered(correctly: false), for: state)
            guard state.missing == nil else {
                // Asked once, never in a loop.
                gateTrace("held — the miss was put back once and missed again")
                await resolve(box, push: push) {
                    await push(TTSTextFrame(chunk: SpeechChunk(
                        text: ComprehensionCheck.heldSentence, isMidSentence: false
                    )))
                    await push(OutcomeFrame(outcome: .abandoned(
                        .internal(ComprehensionCheck.heldSentence)
                    )))
                }
                return
            }
            await resolve(box, push: push) {
                await self.ask(ComprehensionCheckState(
                    dispatch: state.dispatch, gap: state.gap, evidence: state.evidence,
                    question: ComprehensionCheck.missedQuestion(missing),
                    remaining: state.remaining, missing: missing
                ), preamble: nil, push: push)
            }

        case .disputed:
            guard state.missing != nil else {
                // A dispute counts only after a miss; before that, `disputed` is read as an ordinary failed answer.
                record(.answered(correctly: false), for: state)
                await resolve(box, push: push) {
                    await self.ask(ComprehensionCheckState(
                        dispatch: state.dispatch, gap: state.gap, evidence: state.evidence,
                        question: ComprehensionCheck.unheardQuestion,
                        remaining: state.remaining, missing: ComprehensionCheck.unheardQuestion
                    ), preamble: nil, push: push)
                }
                return
            }
            // The person's judgement wins. `corrected(what:)` records what the grader claimed was missing.
            record(.corrected(what: state.missing ?? state.question), for: state)
            await resolve(box, push: push) {}
        }
    }

    /// Anchored on `.topic(brief)`: the gate has no session id or URL. A failed write is traced, not thrown.
    private func record(_ signal: ComprehensionSignal, for state: ComprehensionCheckState) {
        guard let recordSignal else { return }
        do {
            try recordSignal(signal, .topic(state.dispatch.brief))
        } catch {
            trace("comprehension signal not recorded — \(error.localizedDescription)")
        }
    }

    // MARK: - Timeout

    private func deferAnswerClock(for box: Pending, push: Push) {
        answerClockArmed = false
        answerClockStartedAt = nil
        pendingPush = push
        ceilingTask?.cancel()
        ceilingTask = Task { [weak self, spokenCeilingSeconds, sleep] in
            await sleep(spokenCeilingSeconds)
            await self?.spokenCeilingReached(box)
        }
    }

    /// Starts the answer clock rather than abandoning: the player may not be able to report.
    private func spokenCeilingReached(_ box: Pending) {
        guard pending == box, !answerClockArmed else { return }
        gateTrace("question playback not reported after \(Self.seconds(spokenCeilingSeconds)) s "
                  + "— answer clock started anyway, \(Self.seconds(pendingTimeout)) s")
        startAnswerClock(for: box)
    }

    private func startAnswerClock(for box: Pending) {
        guard let push = pendingPush else { return }
        answerClockArmed = true
        answerClockStartedAt = Date()
        ceilingTask?.cancel()
        ceilingTask = nil
        scheduleTimeout(for: box, push: push)
    }

    /// Every path out of a box calls this.
    private func clearPendingClock() {
        ceilingTask?.cancel()
        ceilingTask = nil
        pendingPush = nil
    }

    private func scheduleTimeout(for box: Pending, seconds: TimeInterval? = nil, push: Push) {
        Task { [weak self, timeoutSeconds, sleep] in
            await sleep(seconds ?? timeoutSeconds)
            await self?.timedOut(box, push: push)
        }
    }

    private func timedOut(_ box: Pending, push: Push) async {
        // Silence after a dispatch confirmation opens the native fallback window; other kinds drop.
        guard pending == box else { return }
        if case let .dispatch(kind) = box.subject,
           let onConfirmationTimeout,
           let prompt = box.prompt {
            gateTrace("timed out after \(Self.seconds(pendingTimeout)) s — showing confirmation window")
            await onConfirmationTimeout(prompt) { [weak self] decision in
                await self?.resolveDispatch(decision, box: box, kind: kind, push: push)
            }
            return
        }
        let unheard = unheardReplies
        gateTrace("timed out after \(Self.seconds(pendingTimeout)) s, "
                  + "\(unheard) unheard \(unheard == 1 ? "reply" : "replies") — abandoned")
        await resolve(box, push: push) {
            // Only when somebody actually spoke.
            if unheard > 0 {
                await push(TTSTextFrame(chunk: SpeechChunk(text: Self.unheardTimeoutSentence,
                                                           isMidSentence: false)))
            }
            await push(OutcomeFrame(outcome: .abandoned(
                .internal(Self.unheardTimeoutSentence)
            )))
        }
    }

    /// Runs `effect` only if `box` is still the current pending value (token included), so a stale resume is a no-op.
    private func resolve(_ box: Pending, push: Push, _ effect: () async -> Void) async {
        guard pending == box else { return }
        pending = nil
        clearPendingClock()
        // Before the effect: a confirm's acknowledgement comes a round trip later, and the prompt must not keep playing.
        await push(SpeechCancelFrame(owner: box.speechOwner))
        await effect()
        // Last: the held request is the next turn and must not jump ahead of this answer.
        await flushQueuedUnrelated(push: push)
    }
}

// MARK: - The classification seam

public enum ConfirmationDecision: Sendable, Equatable {
    case confirm
    /// Dispatch this brief instead, built from what the user said.
    case amend(brief: String)
    /// Drop it. No brief is dispatched for this turn.
    case cancel
    /// Not about this question; the question stays open and the request is queued.
    case unrelated
    /// An ASR garble. Re-asked once, then dropped aloud; never confirmed.
    case unclear
}

/// An LLM-backed seam, not a keyword match: "yes, but only X" is a revision. Implemented in `CanvasMac`.
public protocol ConfirmationClassifying: Sendable {
    func classify(brief: String, reply: String) async throws -> ConfirmationDecision
}

// MARK: - Answering a permission question

/// Three answers: "allow all edits" grants the rest of the run, not just this call.
public enum PermissionAnswer: Sendable, Equatable {
    case allow
    /// Accept the CLI's standing grant for edits in this run.
    case allowAll
    case deny

    /// Lives here so tests can pin it; `CanvasMac` is an executable target no test can import.
    public static let classifierInstructions = """
        You are reading a person's spoken reply to a consent question in a \
        hands-free voice assistant. An agent has stopped to ask whether it \
        may do one specific thing (send a message, pay, delete, publish, run \
        a command, write a file); the person answered. Decide what their \
        answer means.

        The question they were answering may end "Say yes allow it, or no \
        deny it" — and, when the agent offered a standing grant, "or say \
        allow all edits". So those phrasings are the expected answers, not \
        unusual ones.

        allow — go ahead with this one thing. The default reading of any \
        agreement that does not mention the rest of the run: "yes allow it", \
        "yes", "go on", "sure, do it".
        allow_all — go ahead, and stop asking about edits for the rest of \
        this run. Only when they clearly widened their answer beyond this one \
        call ("allow all edits", "yes, and stop asking", "just let it edit").
        deny — do not do it: "no deny it", "no", "stop", "don't".
        conditional — yes, but only if something holds or after something \
        else is done first: "yes, but only after I read the pricing", "send \
        it but change the subject first", "pay it if it's under fifty \
        dollars". A yes that only narrows the scope to this one thing ("yes, \
        but only that file") is allow, not conditional.
        unrelated — they were not answering this question at all. They said \
        something about something else: a new request, or a question about \
        another subject. "Also send a codex agent at the flaky upload test" \
        and "what time does the pharmacy shut" are both unrelated — one is \
        about this machine and one is about an errand, and neither is an \
        answer about the action being asked about.
        unclear — the words came through broken and mean nothing either way: \
        "nose top", "ahead life", half a word. Not a decision, not a request. \
        A bare fragment of a yes is also unclear, not an allow: "ahead", "a \
        head", "goal doubt" are pieces of "go ahead" that the transcriber \
        dropped words out of, and an allow given on one of those cannot be \
        taken back. Re-ask instead.

        A terse, sloppy or impatient answer is still an answer, never \
        unrelated: "go", "go ahead", "yeah fine whatever go on", "haan", \
        "nope", "mm do it", "uh go ahead" are allow or deny — a recognisable \
        affirmative or refusal stands however much filler surrounds it. \
        Answer unrelated only when the person is clearly talking about \
        something else, and unclear only when you cannot make words out of \
        it or when all you have is a fragment of a yes.

        If the words are plain but you cannot tell which way they point, \
        answer deny — the agent can ask again, and an action taken on a \
        misread cannot be taken back.

        Answer with ONE word and nothing else: allow, allow_all, deny, \
        conditional, unrelated, or unclear.
        """
}

/// What became of a consent question put to a person by voice.
public enum ConsentVoiceOutcome: Sendable, Equatable {
    case answered(PermissionAnswer)
    case conditional(String)
    case unrelated(String)
    /// Not a no: the question is still open on the island and in the bell.
    case unanswered(reason: String)
}

/// A wrapper, not more `PermissionAnswer` cases: "unrelated" and "unclear" are not answers to report to the broker.
public enum PermissionReplyReading: Sendable, Equatable {
    case answer(PermissionAnswer)
    /// Yes, on a condition; the words are the reply itself.
    case conditional
    /// Not about this question — see `ConfirmationDecision.unrelated`.
    case unrelated
    /// Not readable either way — see `ConfirmationDecision.unclear`.
    case unclear
}

/// Implemented in `CanvasMac` (`LivePermissionClassifier`).
public protocol PermissionClassifying: Sendable {
    func classify(question: String, reply: String) async throws -> PermissionReplyReading
}
