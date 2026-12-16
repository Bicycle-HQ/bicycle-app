import Foundation

/// Everything the hands-free panel renders, derived from `states` only.
public struct ConversationPresentation: Sendable, Equatable {

    /// Whether the user asked for a conversation, unlike `ConversationState`; they disagree when something failed.
    public enum Status: Sendable, Equatable {
        case idle
        /// Model loads and credentials; can take seconds on a cold start.
        case starting
        case live
        case stopping
        case failed
    }

    public private(set) var status: Status = .idle

    /// Only meaningful while `live`.
    public private(set) var state: ConversationState = .off

    /// Held across states that do not carry one. Empty until the first `hearing(_)` of a turn.
    public private(set) var partialTranscript: String = ""

    /// Provisional: history is written only after speech commits.
    public private(set) var assistantResponse: String = ""

    /// Chunks whose first sample reached the device. Utterance boundaries only, no word timings.
    public private(set) var spokenAssistantResponse: String = ""

    /// One of Canvas's fixed lines, shown in the caption while audible. Never written to history.
    public struct SpokenLine: Sendable, Equatable {
        public let id: UInt64
        public let text: String
        /// The caption reveals the text from here at the reply caption's rate.
        public let startedAt: Date
    }

    public private(set) var spokenLine: SpokenLine?
    /// A late, older line event is dropped.
    private var lastLineSequence: UInt64 = 0

    public private(set) var assistantResponseIsGenerating = false

    /// With an expressive voice, speech cues are stripped from shown text and kept for speech.
    public var stripsSpeechCues = false
    /// Cues can split across deltas, so the shown text is stripped from the whole raw text.
    private var rawAssistantResponse = ""
    private var rawSpokenAssistantResponse = ""

    public var isAssistantSpeaking: Bool {
        !assistantResponse.isEmpty && !spokenAssistantResponse.isEmpty
    }

    /// Held until the conversation moves past the question or ends.
    public private(set) var confirming: ConfirmationPrompt?

    /// Survives `off` and the stream ending.
    public private(set) var errorMessage: String?

    /// Separate from app-wide `Readiness`: models for this conversation may still be loading.
    public private(set) var startingDetail: String?

    /// The mic stays open and sends silence; see `VoiceModel.toggleMute()`. False when not live.
    public private(set) var isMicMuted = false

    public init() {}

    /// Ignored unless live, so a mute cannot outlive its conversation.
    public mutating func setMicMuted(_ muted: Bool) {
        guard status == .live || !muted else { return }
        isMicMuted = muted
    }

    /// Only while a reply (or a spoken confirmation question) is speaking; otherwise Stop cuts only the speech queue.
    public var stopCutsReply: Bool {
        guard status == .live else { return false }
        switch state {
        case .speaking, .confirming: return true
        default: return false
        }
    }

    /// The one place the previous error is cleared: the user is trying again.
    public mutating func beginStarting(detail: String = "Preparing voice…") {
        status = .starting
        state = .off
        isMicMuted = false
        partialTranscript = ""
        clearAssistantResponse()
        spokenLine = nil
        confirming = nil
        errorMessage = nil
        startingDetail = detail
    }

    /// Ignored outside startup so a stale loader cannot overwrite a live state.
    public mutating func updateStarting(_ detail: String) {
        guard status == .starting else { return }
        startingDetail = detail
    }

    public mutating func markLive() {
        guard status == .starting else { return }
        status = .live
        state = .listening
        startingDetail = nil
    }

    public mutating func beginStopping() {
        guard status == .live || status == .starting else { return }
        status = .stopping
    }

    /// Ignored once `failed`, so a dying pipeline's `off` does not hide the explanation.
    public mutating func apply(_ incoming: ConversationState) {
        guard status != .failed else { return }
        // The pipeline may report before `markLive`; believe it.
        if status == .starting { status = .live }

        state = incoming

        switch incoming {
        case .listening:
            partialTranscript = ""
            clearAssistantResponse()
            confirming = nil
        case let .hearing(text):
            clearAssistantResponse()
            partialTranscript = text
        case .thinking, .speaking:
            // Keep `partialTranscript`: the words stay while the agent works.
            confirming = nil
        case let .confirming(prompt):
            confirming = prompt
        case .off:
            confirming = nil
        }
    }

    public mutating func beginAssistantResponse() {
        guard status != .failed else { return }
        assistantResponse = ""
        spokenAssistantResponse = ""
        rawAssistantResponse = ""
        rawSpokenAssistantResponse = ""
        assistantResponseIsGenerating = true
    }

    public mutating func appendAssistantDelta(_ delta: String) {
        guard assistantResponseIsGenerating else { return }
        guard stripsSpeechCues else {
            assistantResponse += delta
            return
        }
        rawAssistantResponse += delta
        assistantResponse = SpeechCues.strip(rawAssistantResponse)
    }

    /// Playback can still be draining.
    public mutating func endAssistantResponse() {
        assistantResponseIsGenerating = false
    }

    public mutating func markAssistantSpeechStarted(_ text: String) {
        guard !assistantResponse.isEmpty else { return }
        guard stripsSpeechCues else {
            spokenAssistantResponse += text
            return
        }
        rawSpokenAssistantResponse += text
        spokenAssistantResponse = SpeechCues.strip(rawSpokenAssistantResponse)
    }

    /// `sequence` orders line events across actor hops.
    public mutating func lineStarted(id: UInt64, text: String, sequence: UInt64, at date: Date = Date()) {
        guard sequence > lastLineSequence else { return }
        lastLineSequence = sequence
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        spokenLine = SpokenLine(id: id, text: trimmed, startedAt: date)
    }

    /// Clears only if it is still the one shown.
    public mutating func lineEnded(id: UInt64, sequence: UInt64) {
        guard sequence > lastLineSequence else { return }
        lastLineSequence = sequence
        if spokenLine?.id == id { spokenLine = nil }
    }

    public mutating func commitAssistantResponse() {
        clearAssistantResponse()
    }

    private mutating func clearAssistantResponse() {
        assistantResponse = ""
        spokenAssistantResponse = ""
        rawAssistantResponse = ""
        rawSpokenAssistantResponse = ""
        assistantResponseIsGenerating = false
    }

    /// Terminal: later `apply` calls are ignored.
    public mutating func fail(_ message: String) {
        status = .failed
        state = .off
        isMicMuted = false
        confirming = nil
        clearAssistantResponse()
        startingDetail = nil
        errorMessage = message
    }

    /// Reaching this while `live` means a fatal `ErrorFrame` stopped the pipeline with no reason sent; the mic is closed.
    public mutating func streamEnded() {
        switch status {
        case .live:
            fail("The conversation stopped unexpectedly. Start it again to keep talking.")
        case .starting, .stopping:
            status = .idle
            state = .off
            isMicMuted = false
            partialTranscript = ""
            clearAssistantResponse()
            confirming = nil
            startingDetail = nil
        case .idle, .failed:
            break
        }
    }

    public mutating func markIdle() {
        guard status != .failed else { return }
        status = .idle
        state = .off
        isMicMuted = false
        partialTranscript = ""
        clearAssistantResponse()
        confirming = nil
        startingDetail = nil
    }

    // MARK: - The one control

    /// Separate from `Status`: a cold first model load took 73 s, and the control must say so the whole time.
    public enum Readiness: Sendable, Equatable {
        /// The string is the live progress message.
        case preparing(String)
        case unavailable(String)
        case ready
    }

    /// One value so the view branches once and every combination is testable.
    public struct Control: Sendable, Equatable {
        public let title: String
        public let systemImage: String
        public let isEnabled: Bool
        /// `nil` when the title says everything.
        public let detail: String?
        public let isActive: Bool

        public init(
            title: String, systemImage: String, isEnabled: Bool,
            detail: String?, isActive: Bool
        ) {
            self.title = title
            self.systemImage = systemImage
            self.isEnabled = isEnabled
            self.detail = detail
            self.isActive = isActive
        }
    }
}
