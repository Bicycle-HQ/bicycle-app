import Foundation
import Base
import VoiceTurn

/// The one owner of how much of Bicycle's speech the person heard. Writes each reply to history once, when it
/// finishes playing or is cut; a cut reply is recorded with `notHeardMarker` where hearing stopped, and the model
/// keeps only the heard part (`ConversationMessage.recorded`).
public actor SpokenReplyHistory: SpokenReplies {
    /// A class so a transition can hold the same box across an `await` while `buffer` moves on.
    private final class TurnBuffer {
        /// Keeps speech cues; `fullText`/`spokenText` strip them on read, since a cue can be split across deltas.
        var rawFullText = ""
        var rawSpokenText = ""
        let stripsCues: Bool
        var fullText: String { stripsCues ? SpeechCues.strip(rawFullText) : rawFullText }
        var spokenText: String { stripsCues ? SpeechCues.strip(rawSpokenText) : rawSpokenText }

        init(stripsCues: Bool) {
            self.stripsCues = stripsCues
        }
        /// Set only by a tool call another processor owns the outcome of (`send_to_session`, `draw`).
        var sawDispatchToolCall = false
        var committed = false
        /// The model finishing is not the person having heard.
        var generationEnded = false
        /// Only reports that arrived: `SpeakerSink` drops a report for a turn a barge-in already ended.
        var playbacks: [UtterancePlayback] = []
    }

    private let store: any SpokenReplyRecording & FixedCanvasLineClassifying

    private let onCommitted: (@Sendable () -> Void)?

    /// Not called for a reply that had finished playing. `""` for a false start.
    private let onInterruption: (@Sendable (String) -> Void)?

    private let interruptedSpeech: (@Sendable () async -> SpeechQueue.InterruptedSpeech?)?

    /// Tells a barge-in just after a reply played to its end, before its stop, apart from a cut. `nil` never reports idle.
    private let speechWasIdle: (@Sendable () async -> Bool)?

    private let stripsSpeechCues: Bool

    private var buffer: TurnBuffer

    /// The next reply's box while the previous reply has ended and still waits for its stop.
    private var nextReply: TurnBuffer?

    private var modelBox: TurnBuffer { nextReply ?? buffer }

    private var lastSpokenReply = ""

    private var saidUnheardForThisQuestion = false

    public private(set) var lastInterruptionHeard = ""

    /// `store` must be the same one `UserContextAggregator` uses, or neither sees what the other wrote.
    public init(
        store: any SpokenReplyRecording & FixedCanvasLineClassifying,
        onCommitted: (@Sendable () -> Void)? = nil,
        onInterruption: (@Sendable (String) -> Void)? = nil,
        interruptedSpeech: (@Sendable () async -> SpeechQueue.InterruptedSpeech?)? = nil,
        speechWasIdle: (@Sendable () async -> Bool)? = nil,
        stripsSpeechCues: Bool = false
    ) {
        self.stripsSpeechCues = stripsSpeechCues
        self.buffer = TurnBuffer(stripsCues: stripsSpeechCues)
        self.store = store
        self.onCommitted = onCommitted
        self.onInterruption = onInterruption
        self.interruptedSpeech = interruptedSpeech
        self.speechWasIdle = speechWasIdle
    }

    // MARK: Reports

    public func observe(_ frame: any Frame) async {
        switch frame {
        case let delta as LLMTextFrame:
            modelBox.rawFullText += delta.delta

        case is LLMResponseStartFrame:
            // A new turn while the previous reply still plays out: its text gets its own box; reports stay with the old reply.
            let box = buffer
            if nextReply == nil, box.generationEnded, !box.committed {
                if Self.isEmpty(box) {
                    buffer = TurnBuffer(stripsCues: stripsSpeechCues)
                } else {
                    nextReply = TurnBuffer(stripsCues: stripsSpeechCues)
                }
            }

        case let toolCall as ToolCallFrame:
            if toolCall.name == VoiceTool.sendToSession.name {
                modelBox.sawDispatchToolCall = true
            }
            if VoiceTool.acts(toolCall.name) { await turnActed(toolCall.name) }

        case let acted as TurnActedFrame:
            await turnActed(acted.action)

        case is LLMResponseEndFrame:
            _ = endGeneration()

        case let outcome as OutcomeFrame:
            // A barge-in is the person continuing over the reply, which the continuation rule merges, so it does not close it.
            if case let .abandoned(reason) = outcome.outcome, reason != .bargeIn {
                await store.closeAbandonedTurn()
            }

        case let spoken as SpokenTextFrame:
            // Asides play outside a reply; only the turn's own reply answers it.
            if buffer.rawSpokenText.isEmpty, !buffer.rawFullText.isEmpty { await store.noteReplyStarted() }
            buffer.rawSpokenText += spoken.text

        case let played as UtterancePlayedFrame:
            buffer.playbacks.append(played.playback)

        case is ReplyReplacedFrame:
            // A dispatch line cut the reply: commit it now, whole and marked. The line that follows is its own reply.
            let box = buffer
            advanceBuffer()
            await commitHeard(box)

        case let stopped as TTSStoppedFrame:
            await replyStopped(playedSeconds: stopped.playedSeconds)

        default:
            break
        }
    }

    /// The one door for "this turn acted": its words are never joined onto the next turn's.
    private func turnActed(_ action: String) async {
        Trace.line("history: turn acted action=\(action)")
        await store.noteTurnOutcome()
    }

    public func endGeneration() -> (text: String, sawDispatchToolCall: Bool)? {
        let box = modelBox
        guard !box.generationEnded else { return nil }
        box.generationEnded = true
        return (box.fullText, box.sawDispatchToolCall)
    }

    private func replyStopped(playedSeconds: Double?) async {
        let box = buffer
        var text: String?
        if !box.committed {
            box.committed = true
            // What was spoken, not what was generated.
            rememberSpoken(box.spokenText)
            advanceBuffer()
            text = box.fullText
        }
        await store.finishSpokenReply(playedSeconds: playedSeconds ?? .infinity, interrupted: false)
        guard let text else { return }
        // A reply replaced by a dispatch line was committed then.
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            Trace.line("history: empty reply at its stop, nothing committed")
            return
        }
        await append(text, fixedLine: store.isFixedCanvasLine(text))
        onCommitted?()
    }

    // MARK: Interruptions

    /// Only a barge-in is judged by the one-second rule; what was spoken before a stop still
    /// reaches history.
    public func interrupted(reason: InterruptionReason) async {
        // A reply still playing when the next began is the one the cut took.
        var parkedBox: TurnBuffer?
        if let next = nextReply {
            parkedBox = buffer
            buffer = next
            nextReply = nil
        }
        let box = buffer
        // Replace, not empty: a call during an await below writes to the fresh box.
        buffer = TurnBuffer(stripsCues: stripsSpeechCues)
        if let parkedBox {
            switch reason {
            case .bargeIn:
                let falseStart = await bargedIn(parkedBox)
                await commitHeard(box)
                if falseStart { await store.requestUserTurnMerge() }
            case .stopped, .superseded, .replyCut:
                await commitHeard(parkedBox)
                await commitHeard(box)
            }
            return
        }
        switch reason {
        case .bargeIn: await bargedIn(box)
        case .stopped, .superseded, .replyCut: await commitHeard(box)
        }
    }

    private static func isEmpty(_ box: TurnBuffer) -> Bool {
        box.fullText.isEmpty && box.spokenText.isEmpty && box.playbacks.isEmpty
    }

    /// Commits the full text, marked at the cut unless playback finished, since the box may hold
    /// only the session's first chunk.
    private func commitHeard(_ box: TurnBuffer) async {
        guard !box.committed else { return }
        box.committed = true

        let cut = await interruptedSpeech?()
        let whole = Self.wholeReply(box)
        guard !whole.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let text: String
        if cut == nil, box.generationEnded, !box.playbacks.isEmpty,
           box.playbacks.allSatisfy(\.isComplete) {
            text = whole
            rememberSpoken(text)
        } else {
            var letters = Self.heardLetters(box, cut: cut, whole: whole)
            if cut?.kind == .reply, let estimate = cut?.heard,
               estimate.playedSeconds < Self.minimumHeardSeconds { letters = 0 }
            text = Self.marked(whole, heardLetters: letters)
            rememberSpoken(Self.heardPart(of: text))
        }
        await append(text, fixedLine: store.isFixedCanvasLine(whole))
        onCommitted?()
    }

    @discardableResult
    private func bargedIn(_ box: TurnBuffer) async -> Bool {
        guard !box.committed else { return false }
        box.committed = true

        let cut = await interruptedSpeech?()

        // The reply had already played to its end; only its stop had not arrived. Commit as the stop would.
        let idle = await speechWasIdle?() ?? false
        let finishedText = box.fullText
        if cut == nil, idle, box.generationEnded,
           !finishedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           box.playbacks.allSatisfy(\.isComplete) {
            let frames = box.playbacks.reduce(0) { $0 + $1.framesPlayed }
            let seconds = frames > 0
                ? Double(frames) * Double(UtterancePlayback.frameMilliseconds) / 1000
                : .infinity
            await store.finishSpokenReply(playedSeconds: seconds, interrupted: false)
            lastInterruptionHeard = ""
            rememberSpoken(finishedText)
            await append(finishedText, fixedLine: store.isFixedCanvasLine(finishedText))
            onCommitted?()
            return false
        }

        let pendingReply = await store.hasPendingSpokenReply
        if cut?.kind != .announcement || pendingReply {
            let seconds = cut?.heard?.playedSeconds
                ?? Double((cut?.playbacks ?? box.playbacks).reduce(0) { $0 + $1.framesPlayed }) * 0.08
            await store.finishSpokenReply(playedSeconds: seconds, interrupted: true)
        }

        // Canvas's own words spoken outside this turn: rewrite their line to what was heard; the person's words are a new turn.
        if let cut, cut.kind == .announcement {
            await recordInterruptedAnnouncement(cut)
            return false
        }

        // The barge-in cut speech this turn never produced, so there is no false start to merge.
        guard !box.fullText.isEmpty || !box.spokenText.isEmpty || !box.playbacks.isEmpty else {
            lastInterruptionHeard = ""
            return false
        }

        let whole = Self.wholeReply(box)
        let seconds: Double
        let falseStart: Bool
        if cut?.kind == .reply, let estimate = cut?.heard {
            seconds = estimate.playedSeconds
            falseStart = seconds < Self.minimumHeardSeconds
                || Self.letterCount(estimate.text) == 0
        } else {
            let framesPlayed = box.playbacks.reduce(0) { $0 + $1.framesPlayed }
            seconds = Double(framesPlayed) * Double(UtterancePlayback.frameMilliseconds) / 1000
            falseStart = framesPlayed < Self.heardFrameThreshold
        }
        guard !whole.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            if falseStart { await store.requestUserTurnMerge() }
            lastInterruptionHeard = ""
            onInterruption?("")
            return falseStart
        }
        let letters = falseStart ? 0 : Self.heardLetters(box, cut: cut, whole: whole)
        let text = Self.marked(whole, heardLetters: letters)
        lastInterruptionHeard = falseStart ? "" : text
        rememberSpoken(Self.heardPart(of: text))
        await append(text, fixedLine: store.isFixedCanvasLine(whole))
        // Requested after the append, which otherwise ends any pending merge.
        if falseStart { await store.requestUserTurnMerge() }
        onCommitted?()
        onInterruption?(falseStart ? "" : text + Self.interruptedAfterMarker(seconds: seconds))
        return falseStart
    }

    private func recordInterruptedAnnouncement(_ cut: SpeechQueue.InterruptedSpeech) async {
        let seconds: Double
        let prefix: String
        if let estimate = cut.heard {
            seconds = estimate.playedSeconds
            prefix = estimate.text
        } else {
            seconds = Double(cut.playbacks.reduce(0) { $0 + $1.framesPlayed })
                * Double(UtterancePlayback.frameMilliseconds) / 1000
            prefix = cut.playbacks.map(\.playedPrefix).joined()
        }
        let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard seconds >= Self.minimumHeardSeconds, !trimmed.isEmpty else {
            lastInterruptionHeard = ""
            return
        }
        let heard = trimmed + Self.interruptedAfterMarker(seconds: seconds)
        lastInterruptionHeard = heard
        await store.recordInterruptedCanvasLine(trimmed)
        onInterruption?(heard)
    }

    /// Stored as a Canvas note, not the model's reply, or the model copies it.
    private func append(_ text: String, fixedLine: Bool) async {
        if fixedLine {
            await store.appendCanvasLine(text)
        } else {
            await store.appendAssistant(text)
        }
    }

    // MARK: Boxes

    private func advanceBuffer() {
        buffer = nextReply ?? TurnBuffer(stripsCues: stripsSpeechCues)
        nextReply = nil
    }

    // MARK: The unheard prompt

    private func rememberSpoken(_ text: String) {
        let spoken = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !spoken.isEmpty else { return }
        lastSpokenReply = spoken
        saidUnheardForThisQuestion = false
    }

    public var lastReplyIsAnUnpromptedQuestion: Bool {
        lastSpokenReply.hasSuffix("?") && !saidUnheardForThisQuestion
    }

    /// Set before the caller speaks so a second empty final in that window does not slip past.
    public func claimUnheardPrompt() -> Bool {
        guard lastReplyIsAnUnpromptedQuestion else { return false }
        saidUnheardForThisQuestion = true
        return true
    }

    // MARK: The cut rule

    /// 13 frames of 80 ms (1.04 s). Below this a cut is a false start: the person was finishing
    /// their sentence.
    public static let heardFrameThreshold = 13

    public static let notHeardMarker = NotHeardMarkerStripper.marker

    /// Lower than the exact rule, so an interruption is marked rather than dropped.
    public static let minimumHeardSeconds = 0.3

    /// The time-estimated prefix is approximate, so the history states how long the reply played.
    public static func interruptedAfterMarker(seconds: Double) -> String {
        String(format: "… [interrupted after %.1f s]", seconds)
    }

    private static func wholeReply(_ box: TurnBuffer) -> String {
        box.fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? box.spokenText : box.fullText
    }

    /// Bicycle: the estimate's share of what was sent, in letters so joins count the same. Per-chunk engines: exact.
    private static func heardLetters(_ box: TurnBuffer, cut: SpeechQueue.InterruptedSpeech?,
                                     whole: String) -> Int {
        // A cut streaming reply uses the session-wide time estimate: `Heard.text` is per utterance.
        if cut?.kind == .reply, let cut, let estimate = cut.heard {
            let heard = Heard(playbacks: cut.playbacks)
            let sent = letterCount(heard.sent)
            let total = letterCount(whole)
            guard sent > 0 else { return min(total, letterCount(estimate.text)) }
            let fraction = min(1, max(0, Double(letterCount(estimate.text)) / Double(sent)))
            return Int((fraction * Double(total)).rounded())
        }
        if !box.playbacks.isEmpty {
            return letterCount(Heard(playbacks: box.playbacks).text)
        }
        return letterCount(box.spokenText)
    }

    static func letterCount(_ text: String) -> Int {
        text.reduce(0) { $1.isWhitespace ? $0 : $0 + 1 }
    }

    /// Moved back to the start of the word it would split. Unchanged when all was heard.
    static func marked(_ text: String, heardLetters: Int) -> String {
        var index = text.startIndex
        var counted = 0
        while index < text.endIndex, counted < heardLetters {
            if !text[index].isWhitespace { counted += 1 }
            index = text.index(after: index)
        }
        if index < text.endIndex, !text[index].isWhitespace {
            while index > text.startIndex, !text[text.index(before: index)].isWhitespace {
                index = text.index(before: index)
            }
        }
        let heard = String(text[..<index]).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        let rest = String(text[index...]).replacingOccurrences(of: "^\\s+", with: "", options: .regularExpression)
        if heard.isEmpty { return notHeardMarker + " " + rest }
        if rest.isEmpty { return text }
        return heard + " " + notHeardMarker + " " + rest
    }

    static func heardPart(of text: String) -> String {
        NotHeardMarkerStripper.heardPart(of: text)
    }
}

/// For a chain with no speaker: commits a reply only when cut, so a multi-turn run never sends two
/// user rows in a row. Put it behind `AssistantContextAggregator`.
public actor SpeakerlessReplyCommit: FrameProcessor {
    private let replies: SpokenReplyHistory

    public init(replies: SpokenReplyHistory) { self.replies = replies }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }

    public func interrupted(reason: InterruptionReason, push: Push) async {
        await replies.interrupted(reason: reason)
    }
}
