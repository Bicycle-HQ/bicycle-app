import Base
import Foundation
import KnowledgeBase
import RuntimeCore
import Whiteboard

/// Turns a confirmed transcript into an `LLMRequestFrame` with the whole conversation, and always forwards the frame: `ConfirmationGate` reads it too. Drops only Canvas's own speech heard back.
public actor UserContextAggregator: FrameProcessor {
    private let store: ConversationHistoryStore
    private let boardID: UUID?

    /// While the gate holds a question, the sentence is the gate's: no request is built (else it is answered twice), but the frame still travels. A closure so this node never learns what a confirmation is.
    private let confirmationPending: (@Sendable () async -> Bool)?

    /// Required, no default. Where a repaired dispatch verb is written.
    private let trace: @Sendable (String) -> Void

    /// The echo verdict (`RecentSpeech.verdict`): an echo is consumed, never a turn or an answer to the gate.
    private let ownSpeech: (@Sendable (String, Date?) -> OwnSpeechEcho.Verdict)?

    public init(store: ConversationHistoryStore,
                boardID: UUID? = nil,
                confirmationPending: (@Sendable () async -> Bool)? = nil,
                ownSpeech: (@Sendable (String, Date?) -> OwnSpeechEcho.Verdict)? = nil,
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.store = store
        self.boardID = boardID
        self.confirmationPending = confirmationPending
        self.ownSpeech = ownSpeech
        self.trace = trace
    }

    /// For tests and callers that want to inspect the shared history without
    /// going through `AssistantContextAggregator`.
    public var history: [ConversationMessage] {
        get async { await store.messages }
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let transcription = frame as? TranscriptionFrame else { return await handle(frame, push: push) }
        guard let heard = personWords(transcription) else { return .consumed }
        // A misheard "dispatch" is repaired here, before anything reads the turn. Only speech is repaired.
        let repaired = VoiceTranscriptionVocabulary.repairingDispatchVerb(heard)
        if repaired != heard {
            trace("dispatch verb repaired: before=\"\(heard)\" after=\"\(repaired)\"")
        }
        guard repaired != transcription.text else { return await handle(frame, push: push) }
        // A changed text goes on as a new frame, so everything downstream sees the person's words.
        let replacement = TranscriptionFrame(text: repaired, operationID: transcription.operationID,
                                             startedAt: transcription.startedAt)
        if await handle(replacement, push: push) == .pass { await push(replacement) }
        return .consumed
    }

    /// The person's words in a transcript, judged once; nil when it is all Canvas's own speech heard back.
    private func personWords(_ transcription: TranscriptionFrame) -> String? {
        let text = transcription.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        guard let ownSpeech else { return text }
        guard let words = ownSpeech(text, transcription.startedAt).personWords else {
            trace("own speech heard, not a turn: \"\(text)\"")
            return nil
        }
        return words
    }

    private func handle(_ frame: any Frame, push: Push) async -> FrameDisposition {
        // A transcript and a click (`UserTurnFrame`) are both turns and take the same path.
        let turn: (text: String, context: String?, originBlockID: String?, operationID: UUID?)
        let arrival = frame as? UserTurnFrame
        switch frame {
        case let transcription as TranscriptionFrame:
            turn = (transcription.text, nil, nil, transcription.operationID)
        case let userTurn as UserTurnFrame:
            turn = (userTurn.text, userTurn.context, userTurn.originBlockID, userTurn.operationID)
        default:
            return .pass
        }
        let source = arrival?.source ?? .speech

        // Whitespace-only: no request and no history entry, but the frame is still forwarded for `ConfirmationGate`.
        let trimmed = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .pass }

        // A question is open downstream: the gate reads this first. No request or history entry; the frame still travels.
        if let confirmationPending, await confirmationPending() {
            return .pass
        }

        // An image pasted with no words is kept in the conversation but gets no reply.
        if source != .speech, trimmed == TurnAttachment.pastedImageTurn {
            _ = await store.appendUser(Self.userMessage(text: turn.text, context: turn.context))
            trace("paste held as context kind=image no reply")
            return .consumed
        }

        let messages: [ConversationMessage]
        let requestText: String
        var earlierWords: String?
        let operationID = turn.operationID ?? UUID()
        if source == .speech {
            messages = await store.appendSpokenUser(turn.text, context: turn.context, originBlockID: turn.originBlockID,
                                                    operationID: operationID)
            requestText = await store.pendingSpokenTranscript ?? turn.text
            earlierWords = await store.pendingEarlierWords
        } else {
            messages = await store.appendUser(Self.userMessage(
                text: turn.text, context: turn.context, originBlockID: turn.originBlockID),
                chatText: Self.chatRecord(text: turn.text, context: turn.context, originBlockID: turn.originBlockID,
                                          pressed: arrival?.pressed != nil),
                operationID: operationID)
            requestText = turn.text
        }
        // A `UserTurnFrame` goes downstream before its request: `LLMProcessor` answers inline, so otherwise the gate would seal the previous turn's anchor onto this turn's tool call.
        TurnStages.stamp("asr_final→request", turn.operationID)
        // Analytics: input kind and words for the on-device repeated-request check (never sent).
        let input: ProductTurns.Input = switch source {
        case .speech: .voice
        case .typed: .typed
        case .click: .click
        }
        ProductTurns.begin(operationID, input: input, text: turn.text, boardID: boardID)
        if let arrival {
            let carried = source == .speech ? arrival.with(text: requestText) : arrival
            await push(carried)
            await push(LLMRequestFrame(messages: messages, userUtterance: requestText, newWords: turn.text,
                                       earlierWords: earlierWords, arrival: carried, operationID: operationID))
            return .consumed
        }
        await push(LLMRequestFrame(messages: messages, userUtterance: requestText, newWords: turn.text,
                                   earlierWords: earlierWords, operationID: operationID))
        await push(TranscriptionFrame(text: requestText, operationID: turn.operationID))
        return .consumed
    }

    /// The one place a clicked island's document is folded into the turn: question first, then the labelled document. `originBlockID` carries only that block. No context leaves the text untouched.
    public static func userMessage(text: String, context: String?, originBlockID: String? = nil) -> String {
        guard let context, !context.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return text
        }
        if text.hasPrefix(Self.pastedPrefix) {
            return """
            \(text)

            (\(text.hasPrefix(TurnAttachment.pastedImageTurn) ? Self.pastedImagePreface : Self.pastedPreface)
            \(context)
            )
            """
        }
        if originBlockID != nil {
            return """
            \(text)

            (\(Self.anchoredPreface)
            \(context)
            )
            """
        }
        return """
        \(text)

        (\(Self.clickedIslandPreface)
        \(context)
        )
        """
    }

    /// The person's words only; the context goes to the model, not the bubble. A paste keeps its context: the chat reads the image path from it.
    /// `pressed`: an ask button sent the words, so the chat shows a press, not words the person typed.
    public static func chatRecord(text: String, context: String?, originBlockID: String? = nil,
                                  pressed: Bool = false) -> String {
        if text.hasPrefix(Self.pastedPrefix) {
            return userMessage(text: text, context: context, originBlockID: originBlockID)
        }
        return pressed && originBlockID == nil ? AskPress.chatPrefix + text : text
    }

    /// A constant so the rule and its tests cannot drift.
    static let anchoredPreface = "About this part of the document on screen:"

    /// A paste's turn text starts with this (`PasteIntake.turnText`).
    public static let pastedPrefix = "[pasted]"
    public static let pastedPreface = "The person pasted this on the board:"
    public static let pastedImagePreface = "The person pasted an image on the board. Its file:"

    static let clickedIslandPreface = "This came from the island the person clicked on. Its document:"

    // No `interrupted(push:)` override: no per-turn buffer, and the append happens before the only `await`.
}
