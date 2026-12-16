import Foundation
import Base

// The core's recogniser over the Flux events the web page relays, so `ASRProcessor` runs unchanged.

/// Flux turn text since the last confirm or reset, for the Mac and web transcribers. Counted by
/// words, not string prefix: Flux revises earlier words.
public struct FluxTurnText: Sendable, Equatable {
    /// What `apply` did with one event.
    public enum Outcome: Sendable, Equatable {
        /// The turn is sealed; the event was dropped.
        case sealed
        /// The turn ended; `piece` is the words it added (may be empty).
        case ended(piece: String)
        /// An empty `StartOfTurn` mid-turn; the earlier words were kept.
        case keptPrevious
        /// The turn is open with this text.
        case open
    }

    public private(set) var endedTexts: [String] = []
    public private(set) var endedTurns: Set<Int> = []
    public private(set) var openTurns: [Int: String] = [:]
    /// Words of an open turn a confirm already returned.
    public private(set) var confirmedWords: [Int: Int] = [:]
    /// Sealed by a confirm or reset: later events are dropped until the next `adoptNewConnection`.
    public private(set) var ignoredTurns: Set<Int> = []

    public init() {}

    /// `event == nil` is an `Update`.
    @discardableResult
    public mutating func apply(turn: Int, event: TranscriptEvent?, text: String) -> Outcome {
        if ignoredTurns.contains(turn) { return .sealed }
        switch event {
        case .endOfTurn:
            endedTurns.insert(turn)
            let piece = contribution(turn: turn, text: text)
            openTurns[turn] = nil
            confirmedWords[turn] = nil
            if !piece.isEmpty { endedTexts.append(piece) }
            return .ended(piece: piece)
        case .startOfTurn where text.isEmpty && !(openTurns[turn] ?? "").isEmpty:
            // A StartOfTurn restated with no text keeps the partial.
            return .keptPrevious
        case .startOfTurn, .eagerEndOfTurn, .turnResumed, nil:
            openTurns[turn] = text
            return .open
        }
    }

    public var currentText: String {
        var parts = endedTexts
        for turn in openTurns.keys.sorted() {
            let piece = contribution(turn: turn, text: openTurns[turn] ?? "")
            if !piece.isEmpty { parts.append(piece) }
        }
        return parts.joined(separator: " ")
    }

    public var openTurnsAddNothing: Bool {
        openTurns.allSatisfy { contribution(turn: $0.key, text: $0.value).isEmpty }
    }

    public func openContribution(turn: Int) -> String {
        contribution(turn: turn, text: openTurns[turn] ?? "")
    }

    /// Every ended turn and every open turn with text; an empty open turn stays open as new speech.
    public var sealableTurns: Set<Int> {
        let worded = openTurns.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.keys
        return endedTurns.union(worded)
    }

    /// Ended turns are sealed; open turns keep only the words past the confirm. Returns the sealed turns.
    @discardableResult
    public mutating func commitConfirmed() -> Set<Int> {
        let sealed = endedTurns
        endedTexts = []
        ignoredTurns.formUnion(endedTurns)
        endedTurns = []
        for (turn, turnText) in openTurns {
            confirmedWords[turn] = Self.words(turnText).count
        }
        return sealed
    }

    /// Every turn with words is sealed; an empty open turn stays open. Returns the sealed turns.
    @discardableResult
    public mutating func reset() -> Set<Int> {
        let sealed = sealableTurns
        ignoredTurns.formUnion(sealed)
        endedTurns = []
        openTurns = [:]
        confirmedWords = [:]
        endedTexts = []
        return sealed
    }

    /// A new transcription socket. Its turns count from 0 again, so every seal is forgotten and the
    /// old socket's open turns keep their words. Returns the text kept.
    @discardableResult
    public mutating func adoptNewConnection() -> String {
        for turn in openTurns.keys.sorted() {
            let piece = contribution(turn: turn, text: openTurns[turn] ?? "")
            if !piece.isEmpty { endedTexts.append(piece) }
        }
        openTurns = [:]
        confirmedWords = [:]
        ignoredTurns = []
        endedTurns = []
        return endedTexts.joined(separator: " ")
    }

    private func contribution(turn: Int, text: String) -> String {
        let words = Self.words(text)
        let already = confirmedWords[turn] ?? 0
        guard words.count > already else { return "" }
        return words.dropFirst(already).joined(separator: " ")
    }

    private static func words(_ text: String) -> [Substring] {
        text.split(whereSeparator: { $0.isWhitespace })
    }
}

/// No audio reaches it; the voice head pushes an empty `AudioFrame` after each event so
/// `ASRProcessor` reads the new words. Flux decides end of turn; `EagerEndOfTurn` ends it
/// speculatively.
public actor HostTranscriber: StreamingTranscribing {
    private var text = FluxTurnText()
    private var eager = false

    public init() {}

    /// `event == nil` is an `Update`.
    public func apply(turn: Int, event: TranscriptEvent?, text words: String) {
        guard text.apply(turn: turn, event: event, text: words) != .sealed else {
            Trace.line("asr host event=\(event?.rawValue ?? "update") turn=\(turn) action=ignored_sealed_turn")
            return
        }
        switch event {
        case .eagerEndOfTurn:
            eager = !text.openContribution(turn: turn).trimmingCharacters(in: .whitespaces).isEmpty
        case .endOfTurn, .turnResumed, .startOfTurn, nil:
            if event != .endOfTurn { eager = false }
        }
    }

    /// The page opened a new transcription socket; Flux numbers its turns from 0 again.
    public func connectionOpened() {
        let kept = text.adoptNewConnection()
        eager = false
        Trace.line("asr host socket opened kept_chars=\(kept.count)")
    }

    public var current: String { text.currentText }

    public func append(_ audio: CapturedAudio) async throws {}

    public func volatileTranscript() async -> String { text.currentText }

    public func confirmTranscript() async throws -> String {
        let confirmed = text.currentText
        text.commitConfirmed()
        eager = false
        return confirmed
    }

    public func providerEndedTurn() async -> Bool {
        if eager { return true }
        let ended = text.endedTexts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return !ended.isEmpty && text.openTurnsAddNothing
    }

    /// The turn end is an `EagerEndOfTurn`'s: the reply starts, held, but Flux may resume the turn,
    /// so the final Jev call waits for a real end.
    public func turnEndIsSpeculative() async -> Bool { eager }

    public func reset() async {
        text.reset()
        eager = false
    }
}
