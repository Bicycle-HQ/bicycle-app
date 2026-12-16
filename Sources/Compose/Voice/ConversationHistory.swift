import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// The conversation so far, as messages ready for `VoiceRequest.build`.
public struct ConversationHistory: Sendable, Equatable {
    public private(set) var messages: [ConversationMessage]

    public init(messages: [ConversationMessage] = []) {
        self.messages = messages
    }

    public mutating func appendUser(_ text: String, turn: UUID? = nil) {
        messages.append(ConversationMessage(role: .user, text: text, turns: turn.map { [$0] } ?? []))
    }

    public mutating func appendAssistant(_ text: String) {
        messages.append(ConversationMessage(role: .assistant, text: text))
    }

    /// A note Canvas writes for the model; never the model's words.
    public mutating func appendContext(_ text: String) {
        messages.append(ConversationMessage(role: .context, text: text))
    }

    public mutating func append(_ message: ConversationMessage) {
        messages.append(message)
    }

    /// Only rewrites a Canvas line to what was heard of it after an interruption.
    public mutating func replace(at index: Int, with message: ConversationMessage) {
        guard messages.indices.contains(index) else { return }
        messages[index] = message
    }

    /// Joins a sentence split by a pause into one user turn. `nil` when the last message is not the user's.
    public mutating func mergeIntoLastUser(_ text: String, turn: UUID? = nil) -> String? {
        guard let last = messages.last, last.role == .user else { return nil }
        let merged = last.text + " " + text
        messages[messages.count - 1] = ConversationMessage(role: .user, text: merged,
                                                           turns: last.turns + (turn.map { [$0] } ?? []))
        return merged
    }
}

/// Shared by the user and assistant aggregators, which are separate actors; one actor serializes their appends.
public actor ConversationHistoryStore: ConversationHistoryReading, ConversationLineWriting, SpokenReplyRecording,
    FixedCanvasLineClassifying {
    private var history: ConversationHistory
    /// A sink that throws is reported, and the in-memory append still happens.
    private let sink: ((ConversationMessage.Role, String) throws -> Void)?
    /// Written to disk as the agent's turn; in memory it is an assistant message the model can follow up on.
    private let agentSink: ((String) throws -> Void)?
    private let spokenUserSink: ((UUID, String) throws -> Void)?
    /// Where a Canvas reply is written with the islands it mentioned
    /// `nil` writes the reply through `sink` without them.
    private let replySink: ((String, [String]) throws -> Void)?
    /// First mention first, once each. Dropped when the person speaks again before the commit.
    private var replyIslandIDs: [String] = []
    /// `op` is the turn whose record decides whether new words join it (`TurnWords`).
    private var pendingSpokenUser: (id: UUID, index: Int, text: String, op: UUID)? {
        didSet { pendingSpokenText.set(pendingSpokenUser?.text) }
    }
    private nonisolated let pendingSpokenText = LiveValue<String?>(nil)
    /// Read without an actor hop by the interruption stage.
    public nonisolated var pendingSpokenTranscriptNow: String? { pendingSpokenText.value }
    public var pendingSpokenTranscript: String? { pendingSpokenUser?.text }
    /// How much of the reply had played when the person began speaking: the physical fact behind `unheard`.
    private var continuationOnsetSeconds: Double?
    /// Speech that decoded nothing (noise, a cough, the reply's echo) is not a continuation.
    private var continuationDecoded = false
    /// The last typed turn, while no spoken one followed it.
    private var typedTurn: UUID?
    private var latestTurn: UUID? { pendingSpokenUser?.op ?? typedTurn }
    /// The pending message's words before the latest final; `nil` when that final started the message.
    public private(set) var pendingEarlierWords: String?
    public private(set) var hasPendingSpokenReply = false {
        didSet { pendingSpokenReply.set(hasPendingSpokenReply) }
    }
    private nonisolated let pendingSpokenReply = LiveFlag()
    /// Read without an actor hop by the interruption stage on every ASR partial.
    public nonisolated var hasPendingSpokenReplyNow: Bool { pendingSpokenReply.value }
    public static let continuationAudioSeconds = 2.0
    public private(set) var onSinkError: (@Sendable (String) -> Void)?
    public func setOnSinkError(_ handler: @escaping @Sendable (String) -> Void) { onSinkError = handler }

    public init(_ history: ConversationHistory = ConversationHistory(),
                sink: ((ConversationMessage.Role, String) throws -> Void)? = nil,
                agentSink: ((String) throws -> Void)? = nil,
                spokenUserSink: ((UUID, String) throws -> Void)? = nil,
                replySink: ((String, [String]) throws -> Void)? = nil) {
        self.history = history
        self.sink = sink
        self.replySink = replySink
        self.agentSink = agentSink
        self.spokenUserSink = spokenUserSink
    }

    /// Covered messages stay in the store and ledger but are not sent; the summary says what they said.
    private var coveredCount = 0

    public var messages: [ConversationMessage] { history.messages }

    /// A typed turn's reply cut as a false start. An empty heard-text estimate must not override the spoken path's decision.
    public func requestUserTurnMerge() {
        guard pendingSpokenUser == nil, let typedTurn else { return }
        TurnWords.note(.unheard, op: typedTurn)
    }

    public var messagesForRequest: [ConversationMessage] {
        Array(history.messages.dropFirst(coveredCount))
    }

    /// Leaves out a spoken message still waiting for its reply; the speculative Jev calls add the turn's words themselves.
    public var messagesBeforePendingTurn: [ConversationMessage] {
        guard hasPendingSpokenReply, let pending = pendingSpokenUser,
              pending.index >= coveredCount, pending.index <= history.messages.count
        else { return messagesForRequest }
        return Array(history.messages[coveredCount..<pending.index])
    }

    /// Clamped and never goes backwards, so a late regeneration cannot un-cover turns.
    public func markCovered(through count: Int) {
        let requested = min(max(coveredCount, count), history.messages.count)
        if let pending = pendingSpokenUser, hasPendingSpokenReply || continuesPendingTurn {
            coveredCount = min(requested, pending.index)
        } else { coveredCount = requested }
    }

    /// Only confirmed ASR segments are appended.
    @discardableResult
    public func appendSpokenUser(_ text: String, context: String? = nil, originBlockID: String? = nil,
                                 operationID: UUID = UUID()) -> [ConversationMessage] {
        replyIslandIDs = []
        let id: UUID
        let combined: String
        if continuesPendingTurn, let pending = pendingSpokenUser, history.messages.indices.contains(pending.index) {
            id = pending.id
            combined = pending.text + " " + text
            pendingEarlierWords = pending.text
            Trace.line("history: words joined onto the unanswered turn earlier=\"\(pending.text.prefix(80))\""
                       + " new=\"\(text.prefix(80))\"")
            pendingSpokenUser = (id, pending.index, combined, operationID)
            if pending.index == history.messages.count - 1 {
                history.replace(at: pending.index, with: ConversationMessage(role: .user, text: UserContextAggregator.userMessage(
                    text: combined, context: context, originBlockID: originBlockID),
                    turns: history.messages[pending.index].turns + [operationID]))
            } else {
                // What the person heard of Bicycle's reply, or a Canvas note, came between: the new words follow it.
                history.appendUser(UserContextAggregator.userMessage(text: text, context: context, originBlockID: originBlockID),
                                   turn: operationID)
            }
            // A summary must not hide the message being revised.
            coveredCount = min(coveredCount, pending.index)
        } else {
            id = UUID()
            combined = text
            pendingEarlierWords = nil
            pendingSpokenUser = (id, history.messages.count, combined, operationID)
            history.appendUser(UserContextAggregator.userMessage(
                text: combined, context: context, originBlockID: originBlockID), turn: operationID)
        }
        typedTurn = nil
        continuationOnsetSeconds = nil
        continuationDecoded = false
        hasPendingSpokenReply = true
        // The chat keeps the person's words; the model gets the context in memory.
        let persistedText = UserContextAggregator.chatRecord(text: combined, context: context, originBlockID: originBlockID)
        if persistedText == combined, let context, !context.isEmpty {
            Trace.line("chat user turn words only chars=\(persistedText.count) context_chars=\(context.count)")
        }
        if let spokenUserSink {
            do { try spokenUserSink(id, persistedText) }
            catch { onSinkError?(error.localizedDescription) }
        } else {
            persist(.user, persistedText)
        }
        return messagesForRequest
    }

    private var continuesPendingTurn: Bool {
        pendingSpokenUser.map { TurnWords.continues($0.op, spoken: true) } ?? false
    }

    public func noteReplyStarted() {
        if let latestTurn { TurnWords.note(.answered, op: latestTurn) }
    }

    /// Playback reports decide whether the next speech continues this message. Only an onset while a reply is pending counts.
    public func noteSpokenContinuation(playedSeconds: Double?) {
        continuationOnsetSeconds = hasPendingSpokenReply ? playedSeconds : nil
        continuationDecoded = false
    }

    /// ASR can deliver the first word after a short reply ended; a recorded onset still belongs to its continuation window.
    public func confirmSpokenContinuation() {
        if continuationOnsetSeconds != nil { continuationDecoded = true }
        guard !hasPendingSpokenReply, let pending = pendingSpokenUser,
              let seconds = continuationOnsetSeconds, seconds < Self.continuationAudioSeconds else { return }
        TurnWords.note(.unheard, op: pending.op)
    }

    /// Everything spoken before the reply has played two seconds is one turn. A reply that played out closes the turn.
    public func finishSpokenReply(playedSeconds: Double, interrupted: Bool) {
        let wasPending = hasPendingSpokenReply
        hasPendingSpokenReply = false
        // A finished reply closed its turn; a later barge-in does not reopen it.
        guard wasPending, let pending = pendingSpokenUser else { return }
        // Speech with no decoded words yet is decided by `confirmSpokenContinuation`.
        let onset: Double? = interrupted ? continuationOnsetSeconds ?? playedSeconds
            : continuationDecoded ? continuationOnsetSeconds : nil
        if let onset, onset < Self.continuationAudioSeconds { TurnWords.note(.unheard, op: pending.op) }
    }

    public func noteIslandMention(_ islandID: String) {
        guard !replyIslandIDs.contains(islandID) else { return }
        replyIslandIDs.append(islandID)
    }

    /// The latest turn acted: the next words start a turn of their own.
    public func noteTurnOutcome() {
        if let latestTurn { TurnWords.note(.acted, op: latestTurn) }
    }

    /// An abandoned turn closes its message, so later turns are not merged into it. Its words stay in the history.
    public func closeAbandonedTurn() {
        if let latestTurn { TurnWords.note(.cancelled, op: latestTurn) }
        hasPendingSpokenReply = false
        continuationOnsetSeconds = nil
        continuationDecoded = false
    }

    /// The last spoken message's words when it got no answer and no outcome; read at conversation end so the next one can ask again.
    public var unansweredSpokenTurn: String? {
        guard let pending = pendingSpokenUser, !TurnWords.isSpent(pending.op),
              history.messages.indices.contains(pending.index),
              history.messages.last?.role == .user else { return nil }
        let words = pending.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return words.isEmpty ? nil : words
    }

    /// `chatText` is what the ledger keeps when it differs from what the
    /// model is sent (the person's words without the on-screen context).
    @discardableResult
    public func appendUser(_ text: String, chatText: String? = nil, operationID: UUID = UUID()) -> [ConversationMessage] {
        replyIslandIDs = []
        let joins = pendingSpokenUser == nil && typedTurn.map { TurnWords.continues($0, spoken: false) } == true
        pendingSpokenUser = nil
        typedTurn = operationID
        continuationOnsetSeconds = nil
        hasPendingSpokenReply = false
        if joins, let merged = history.mergeIntoLastUser(text, turn: operationID) {
            // The whole merged sentence is persisted; the earlier half row stays as a true record.
            persist(.user, merged)
            // A merged turn must not re-send messages the summary already covers.
            return messagesForRequest
        }
        history.appendUser(text, turn: operationID)
        if let chatText, chatText != text {
            Trace.line("chat user turn words only chars=\(chatText.count) model_chars=\(text.count)")
        }
        persist(.user, chatText ?? text)
        return messagesForRequest
    }

    /// `text` is the ledger's record; the model keeps only what the person heard of it.
    @discardableResult
    public func appendAssistant(_ text: String) -> [ConversationMessage] {
        noteReplyStarted()
        hasPendingSpokenReply = false
        if let heard = ConversationMessage.recorded(role: .assistant, text: text) { history.append(heard) }
        let islands = replyIslandIDs
        replyIslandIDs = []
        if let replySink {
            do { try replySink(text, islands) } catch { onSinkError?(error.localizedDescription) }
        } else {
            persist(.assistant, text)
        }
        return messagesForRequest
    }

    /// The model sees it as a Canvas note, not its own reply. Ends any pending merge.
    @discardableResult
    public func appendCanvasLine(_ text: String) -> [ConversationMessage] {
        noteReplyStarted()
        if let heard = ConversationMessage.recorded(role: .context, text: text, prefix: ConversationMessage.canvasLinePrefix) {
            history.append(heard)
        }
        persist(.assistant, text)
        return messagesForRequest
    }

    /// In memory only; the caller writes the ledger, so the line is not taken for the voice model's reply.
    @discardableResult
    public func noteCanvasLine(_ text: String) -> [ConversationMessage] {
        if pendingSpokenUser == nil, let typedTurn { TurnWords.note(.answered, op: typedTurn) }
        history.appendContext(ConversationMessage.canvasLinePrefix + text)
        return messagesForRequest
    }

    /// A `context` note in memory, so the model reads it as labelled context; `.agent` on disk.
    @discardableResult
    public func appendAgent(_ text: String) -> [ConversationMessage] {
        history.appendContext(text)
        if let agentSink {
            do { try agentSink(text) } catch { onSinkError?(error.localizedDescription) }
        }
        return messagesForRequest
    }

    /// Keeps only the heard words of the latest `[Canvas]` line; appended as a new one when there is none.
    public func recordInterruptedCanvasLine(_ heard: String) {
        let line = ConversationMessage.canvasLinePrefix + heard
        let words = heard.split(whereSeparator: \.isWhitespace).count
        let index = history.messages.lastIndex { $0.text.hasPrefix(ConversationMessage.canvasLinePrefix) }
        if index == nil { _ = appendAgent(line) }
        let at = index ?? history.messages.count - 1
        history.replace(at: at, with: ConversationMessage(role: history.messages[at].role, text: line, heardWords: words))
    }

    private func persist(_ role: ConversationMessage.Role, _ text: String) {
        guard let sink else { return }
        do { try sink(role, text) } catch { onSinkError?(error.localizedDescription) }
    }
}

/// The summary the live prompt uses, and how far the history is covered. Coverage is taken when a regeneration starts: turns spoken during it are not in it.
public actor LiveSummary {

    private let history: ConversationHistoryStore
    private var pendingCoverage: Int?
    public private(set) var text: String?

    public init(history: ConversationHistoryStore, text: String? = nil) {
        self.history = history
        self.text = text
    }

    public func regenerationStarted() async {
        pendingCoverage = await history.messages.count
    }

    /// A failure or a skip changes nothing.
    public func landed(_ outcome: ConversationSummarizer.Outcome) async {
        let coverage = pendingCoverage
        pendingCoverage = nil
        guard case let .recorded(summary) = outcome else { return }
        text = summary.text
        if let coverage { await history.markCovered(through: coverage) }
    }
}

/// The voice model reads these next turn, so they must say what is true at that point.
public enum BackgroundTaskHistoryLine {
    public static func cancelled(brief: String) -> String {
        "[Task cancelled] \(brief)"
    }

    /// Says the replacement is running; a bare cancelled line made the model cancel again.
    public static func rerouted(brief: String, to destination: String) -> String {
        "[Task rerouted to \(destination)] \(brief)"
    }
}

extension ConversationHistoryStore {
    /// `FixedCanvasLineClassifying`: the speaker side's history writer
    /// asks whether a reply is one of Canvas's fixed lines.
    public nonisolated func isFixedCanvasLine(_ text: String) -> Bool { CanvasLines.isFixedLine(text) }
}
