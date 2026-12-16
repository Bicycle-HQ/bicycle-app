import Foundation

/// Anything that travels the pipeline. A protocol so a new frame is a new struct, not an enum edit.
public protocol Frame: Sendable {}

/// Delivered ahead of the queue; causes cancel + flush in every node it reaches.
public protocol SystemFrame: Frame {}
public struct StartFrame: SystemFrame {                  // pipeline start-up
    public init() {}
}
public struct StartInterruptionFrame: SystemFrame {
    public let reason: InterruptionReason
    public init(reason: InterruptionReason) { self.reason = reason }
}
public struct StopFrame: SystemFrame {                    // pipeline teardown
    public init() {}
}
public struct ErrorFrame: SystemFrame {
    public let message: String
    public let fatal: Bool
    public init(message: String, fatal: Bool) {
        self.message = message
        self.fatal = fatal
    }
}

public enum InterruptionReason: Sendable {
    case bargeIn        // the user spoke over the agent
    case stopped        // the user ended the conversation
    case superseded      // a NEW TURN began while this one was still in flight
    case replyCut       // the user pressed Stop on the reply; the conversation goes on
}
public enum StopReason: Sendable { case silence, cap }
public struct ConversationMessage: Sendable, Equatable {
    /// `context` is a Canvas-written note for the model, folded into the next user turn, labelled.
    public enum Role: String, Sendable { case user, assistant, context }
    public let role: Role
    public let text: String
    /// Set when Bicycle's line was cut: how many of its words the person heard. `text` holds only those words.
    public let heardWords: Int?
    /// The turns whose captured attachments (`TurnRecords.attachments(for:)`) ride this user message.
    public let turns: [UUID]

    public init(role: Role, text: String, heardWords: Int? = nil, turns: [UUID] = []) {
        self.role = role
        self.text = text
        self.heardWords = heardWords
        self.turns = turns
    }

    public static let canvasLinePrefix = "[Canvas] "
}

// MARK: - Queued, in order.

/// The only kind of frame the queue may discard under overload (old audio is the right thing to lose).
/// Never conform a frame a turn depends on: a dropped `LLMResponseEndFrame` silences a whole reply.
public protocol DroppableUnderLoad: Frame {}

extension AudioFrame: DroppableUnderLoad {}
extension VoiceActivityFrame: DroppableUnderLoad {}
extension InterimTranscriptionFrame: DroppableUnderLoad {}

public struct AudioFrame: Frame {
    public let audio: CapturedAudio
    public init(audio: CapturedAudio) { self.audio = audio }
}
public struct VoiceActivityFrame: Frame {
    public let probability: Float
    public let isAboveThreshold: Bool
    public init(probability: Float, isAboveThreshold: Bool) {
        self.probability = probability
        self.isAboveThreshold = isAboveThreshold
    }
}
public struct UserStartedSpeakingFrame: Frame {
    public init() {}
}
public struct UserStoppedSpeakingFrame: Frame {
    public let reason: StopReason   // .silence, .cap

    /// Which rule ended the turn, in the detector's words. Nil outside the VAD path.
    public let decisionReason: String?

    /// Seconds of trailing silence when the turn ended.
    public let silenceSeconds: TimeInterval?

    public init(
        reason: StopReason,
        decisionReason: String? = nil,
        silenceSeconds: TimeInterval? = nil
    ) {
        self.reason = reason
        self.decisionReason = decisionReason
        self.silenceSeconds = silenceSeconds
    }
}
/// The person kept speaking after an early turn end: the pending reply is cancelled and the rest merges into the same message.
public struct TurnResumedFrame: Frame {
    public init() {}
}
public struct InterimTranscriptionFrame: Frame { // display only
    public let text: String
    /// Stable for partials and the final transcript of one spoken turn.
    public let operationID: UUID?
    /// When the recogniser gave this turn's first words; nil when unknown. Read by `RecentSpeech.verdict`.
    public let startedAt: Date?
    public init(text: String, operationID: UUID? = nil, startedAt: Date? = nil) {
        self.text = text
        self.operationID = operationID
        self.startedAt = startedAt
    }
}
public struct TranscriptionFrame: Frame {                    // Parakeet 0.6B
    public let text: String
    public let operationID: UUID?
    /// When the recogniser gave this turn's first words; nil when unknown.
    public let startedAt: Date?
    public init(text: String, operationID: UUID? = nil, startedAt: Date? = nil) {
        self.text = text
        self.operationID = operationID
        self.startedAt = startedAt
    }
}
/// When the ASR committed a turn's final transcript, on `TurnTiming.now`'s clock. Read only by `TraceProcessor`.
public struct FinalTranscriptTimeFrame: Frame {
    public let operationID: UUID
    public let stoppedAt: TimeInterval
    public let at: TimeInterval
    public init(operationID: UUID, stoppedAt: TimeInterval, at: TimeInterval) {
        self.operationID = operationID
        self.stoppedAt = stoppedAt
        self.at = at
    }
}
/// The first streamed text of a reply. Read only by `TraceProcessor`.
public struct ReplyFirstTokenFrame: Frame {
    public let turnID: UUID
    public init(turnID: UUID) { self.turnID = turnID }
}
/// A user turn that did not come from the microphone, e.g. an island click; every interaction goes through the voice model.
/// Not a `TranscriptionFrame`: that would corrupt the ASR count and the gate's `heardSinceAsking` guard.
public struct UserTurnFrame: Frame {
    public let text: String
    public let context: String?
    /// The island whose page was clicked; anything minted for this turn gets an arrow from it.
    public let originIslandID: String?
    /// The block this turn is about: decides where the answer lands. Nil for the whole document or no island.
    public let originBlockID: String?
    /// How the words arrived, set once where they arrive; every later stage reads it.
    public let source: Decide.TurnSource
    /// The ASR operation id when spoken, so request and reply name the same turn. Nil for a click.
    public let operationID: UUID?
    /// The ask button pressed (`source == .click`); `text` is its label.
    public let pressed: AskPress?
    public init(text: String, context: String?, originIslandID: String? = nil,
                originBlockID: String? = nil, source: Decide.TurnSource, pressed: AskPress? = nil,
                operationID: UUID? = nil) {
        self.text = text
        self.context = context
        self.originIslandID = originIslandID
        self.originBlockID = originBlockID
        self.source = source
        self.operationID = operationID
        self.pressed = pressed
    }

    /// The same turn with other words, e.g. joined onto an unfinished spoken request.
    public func with(text: String) -> UserTurnFrame {
        UserTurnFrame(text: text, context: context, originIslandID: originIslandID, originBlockID: originBlockID,
                      source: source, pressed: pressed, operationID: operationID)
    }
}
public struct LLMRequestFrame: Frame {
    public let messages: [ConversationMessage]
    public let operationID: UUID
    /// The current request for local guards; not reconstructed from history. `earlierWords` then `newWords`.
    public let userUtterance: String?
    /// What this turn said; word-rule cues read these so the earlier half cannot hide a cue.
    public let newWords: String?
    /// The unused turn's words these joined (`ConversationHistoryStore`).
    public let earlierWords: String?
    /// The turn that arrived; nil for a transcript, which is speech with no island or ask.
    public let arrival: UserTurnFrame?
    public init(messages: [ConversationMessage], userUtterance: String? = nil,
                newWords: String? = nil, earlierWords: String? = nil,
                arrival: UserTurnFrame? = nil, operationID: UUID = UUID()) {
        self.messages = messages
        self.userUtterance = userUtterance
        self.newWords = newWords ?? userUtterance
        self.earlierWords = earlierWords
        self.arrival = arrival
        self.operationID = operationID
    }

    public var source: Decide.TurnSource { arrival?.source ?? .speech }
}
public struct LLMResponseStartFrame: Frame {
    /// The user turn this reply answers. The cue stage resets whiteboard cues only when it changes.
    public let turnID: UUID?
    /// `SpeakerSink` positions the reply's chunks against it.
    public let replyID: UUID?
    public init(turnID: UUID? = nil, replyID: UUID? = nil) {
        self.turnID = turnID
        self.replyID = replyID
    }
}
/// A plan `Decide.plan` made; a turn can carry several, ordered by `plan.version`.
public struct TurnPlanFrame: Frame {
    public let plan: Decide.TurnPlan
    /// `nil` for an event.
    public let turnID: UUID?
    /// A held pause plan: nothing ran and the voice did not start on it.
    public let held: Bool
    public init(plan: Decide.TurnPlan, turnID: UUID? = nil, held: Bool = false) {
        self.plan = plan
        self.turnID = turnID
        self.held = held
    }
}
public struct LLMTextFrame: Frame {
    public let delta: String
    public init(delta: String) { self.delta = delta }
}
/// One streamed text block finished: a flush point so the opening line is not spoken after a tool's outcome.
/// Never pushed for tool-use blocks.
public struct LLMTextBlockEndFrame: Frame {
    public init() {}
}
public struct ToolCallFrame: Frame {
    public let name: String
    public let input: [String: String]
    public let operationID: UUID?
    /// Destructive local effects are authorized from this, never from model output or history.
    public let userUtterance: String?
    /// Jev's presentation answers on a Canvas-built dispatch; ride the run to its island's author. `nil` on model calls.
    public let presentation: JevAnswers.Presentation?
    public init(name: String, input: [String: String], userUtterance: String? = nil,
                operationID: UUID? = nil, presentation: JevAnswers.Presentation? = nil) {
        self.presentation = presentation
        self.name = name
        self.input = input
        self.userUtterance = userUtterance
        self.operationID = operationID
    }
}
public struct LLMResponseEndFrame: Frame {
    public let stopReason: String?
    public init(stopReason: String?) { self.stopReason = stopReason }
}
/// A marker parsed out of the model's text by `CueProcessor`. `offset` is in characters of cleaned text since the response start.
public struct CueFrame: Frame {
    public enum Kind: Sendable, Equatable {
        case show(Address)
    }
    public let kind: Kind
    public let offset: Int
    public let walk: Bool
    public init(kind: Kind, offset: Int, walk: Bool = false) {
        self.kind = kind
        self.offset = offset
        self.walk = walk
    }
}
public struct TTSTextFrame: Frame {
    public let chunk: SpeechChunk
    public let owner: String?
    /// Show cues whose words begin in this chunk, at offsets in `chunk.text`. Empty for Canvas's own lines.
    public let cues: [Cue]
    public init(chunk: SpeechChunk, owner: String? = nil, cues: [Cue] = []) {
        self.chunk = chunk
        self.owner = owner
        self.cues = cues
    }
}

public struct SpeechCancelFrame: Frame {
    public let owner: String
    public init(owner: String) { self.owner = owner }
}

// ── Travel UPSTREAM: emitted by `SpeakerSink`, consumed nearer the head (barge-in and context commit need them).
public struct TTSStartedFrame: Frame {                                           // first audio of a reply
    public init() {}
}
/// The turn changed something (the board, the view, a task) without a tool call; names the action for history.
public struct TurnActedFrame: Frame {
    public let action: String
    public init(action: String) { self.action = action }
}
public struct SpokenTextFrame: Frame {                                          // one chunk committed to speech queue
    public let text: String
    public init(text: String) { self.text = text }
}
/// The device began playing this chunk (first-sample callback). Use it for UI that must wait for audible speech.
public struct SpeechStartedFrame: Frame {
    public let text: String
    public init(text: String) { self.text = text }
}
public struct TTSStoppedFrame: Frame {                                          // the reply finished
    public let playedSeconds: Double?
    public init(playedSeconds: Double? = nil) { self.playedSeconds = playedSeconds }
}
/// Upstream only: a `.replace` dispatch line cut the playing reply, which is committed now.
public struct ReplyReplacedFrame: Frame {
    public init() {}
}
/// One utterance's audio ended, played through or cut. Upstream only; the only frame that says a sentence was heard to the end.
public struct UtterancePlayedFrame: Frame {
    public let playback: UtterancePlayback
    /// `nil` for speech that is not a model reply.
    public let position: SpokenPosition?
    /// A cut report from the system voice counts no frames; this says its audio had begun.
    public let started: Bool
    public init(playback: UtterancePlayback, position: SpokenPosition? = nil, started: Bool = false) {
        self.playback = playback
        self.position = position
        self.started = started
    }
}
public struct DispatchRequestFrame: Frame {
    public let brief: String
    public init(brief: String) { self.brief = brief }
}
public struct ConfirmationRequestFrame: Frame {
    public let brief: String
    /// The model's restatement, so the panel renders the sentence the speaker plays. Empty: both echo the brief.
    public let understood: String
    public init(brief: String, understood: String = "") {
        self.brief = brief
        self.understood = understood
    }
}
/// A consent question is open; `ConfirmationGate` reads the next thing said as the answer. Never produces a `DispatchFrame`.
public struct ConsentQuestionFrame: Frame {
    public let question: String
    /// `ConsentCoordinator.Consent.id`, or a blocked tool call's permission request id.
    public let consentID: String
    /// `false` when the event path already said it; the gate only listens.
    public let speak: Bool
    /// When voice answers stop being taken. `nil` means a minute from when the gate arms.
    public let expiresAt: Date?
    public init(question: String, consentID: String, speak: Bool = true, expiresAt: Date? = nil) {
        self.question = question
        self.consentID = consentID
        self.speak = speak
        self.expiresAt = expiresAt
    }
}

public struct ConsentWithdrawnFrame: Frame {
    public let consentID: String
    public init(consentID: String) { self.consentID = consentID }
}

/// Find something out, or change something. Written by the model with the brief.
public enum DispatchIntent: String, Sendable, Equatable, CaseIterable {
    case read, change
}

/// How the person asked to understand it. Absent when the question did not say.
public enum DispatchForm: String, Sendable, Equatable, CaseIterable, Codable {
    case walk, picture, compare, whatIf = "what-if", answer

    /// Finishes the researcher prompt's sentence "They asked for: ...".
    public var spoken: String {
        switch self {
        case .walk: "a walk through one real case"
        case .picture: "a picture of what exists and what connects"
        case .compare: "a comparison"
        case .whatIf: "a what-if they can set themselves"
        case .answer: "an answer"
        }
    }
}

/// An explicit spoken stop of background work. Cannot carry a brief or launch work.
public struct BackgroundTaskCancellationFrame: Frame {
    /// Empty means the one active task; `all` only when the person asked for all.
    public let target: String
    public let operationID: UUID?
    public init(target: String, operationID: UUID? = nil) {
        self.target = target
        self.operationID = operationID
    }
}

/// `site` is read like an address bar entry; empty opens Google's home page.
public struct BrowserTabOpenFrame: Frame {
    public let site: String
    public init(site: String) { self.site = site }
}

public struct StateFrame: Frame {                                              // for the UI
    public let state: ConversationState
    public init(state: ConversationState) { self.state = state }
}

public enum Direction: Sendable { case downstream, upstream }

/// The question on screen: the brief and the spoken restatement, so the panel matches what was heard.
public struct ConfirmationPrompt: Sendable, Equatable {
    public let brief: String
    /// Empty when the model ignored the schema; the panel then echoes the brief.
    public let understood: String
    public init(brief: String, understood: String = "") {
        self.brief = brief
        self.understood = understood
    }
}

public enum ConversationState: Sendable, Equatable {
    case off
    case listening
    case hearing(String)
    case thinking
    case speaking
    case confirming(ConfirmationPrompt)
}
