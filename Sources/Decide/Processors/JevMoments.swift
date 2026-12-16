import Foundation
import KnowledgeBase

/// When the early and pause Jev calls are made in one turn. Pure; `LLMProcessor` makes the calls.
public struct SpeculativeMoments: Sendable {
    public static let earlyContentWords = 6

    public enum Call: Sendable, Equatable {
        /// Ask `needs_board_memory` on this partial.
        case early(String)
        /// Ask `JevAnswers.pauseQuestions(for:)` on this partial.
        case pause(String)
    }

    public private(set) var latestPartial = ""
    public private(set) var askedEarly = false
    private var heardSpeech = false
    private var paused = false
    private var lastPauseText: String?

    public init() {}

    public mutating func partial(_ text: String) -> [Call] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        latestPartial = text
        var calls: [Call] = []
        if !askedEarly, BoardRetrievalPrefetch.contentWords(text).count >= Self.earlyContentWords {
            askedEarly = true
            calls.append(.early(text))
        }
        // Words delivered after the silence began belong to the same pause; asked again on them.
        if paused, text != lastPauseText {
            lastPauseText = text
            calls.append(.pause(text))
        } else if !paused, text != lastPauseText, Self.endsASentence(text) {
            // A recognizer-closed sentence often arrives before the VAD frame that marks the pause (256 ms chunks).
            lastPauseText = text
            calls.append(.pause(text))
        }
        return calls
    }

    /// The first frame below the threshold after speech is the pause.
    public mutating func voiceActivity(aboveThreshold: Bool) -> Call? {
        if aboveThreshold {
            heardSpeech = true
            paused = false
            return nil
        }
        guard heardSpeech, !paused else { return nil }
        paused = true
        heardSpeech = false
        guard !latestPartial.isEmpty, latestPartial != lastPauseText else { return nil }
        lastPauseText = latestPartial
        return .pause(latestPartial)
    }

    static func endsASentence(_ text: String) -> Bool {
        guard let last = text.last, ".?!".contains(last) else { return false }
        return BoardRetrievalPrefetch.contentWords(text).count >= pauseContentWords
    }

    /// "Hi." alone is not a request.
    public static let pauseContentWords = 3

    public mutating func endTurn() {
        self = SpeculativeMoments()
    }
}
