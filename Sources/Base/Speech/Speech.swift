import Foundation

// Every utterance goes through `Speaker`, the only code that hands text to `SpeechQueue`.

/// How urgently a notice wants the floor. `QueueSpeaker.start` holds a `waitForPause` line until the floor is free.
public enum Urgency: Sendable, Equatable, Hashable {
    case interrupt
    /// Wait until the person and the current reply have finished.
    case waitForPause
    /// Show it on the board; say nothing.
    case showOnly
}

public enum SpeechKind: Sendable, Equatable {
    case reply
    /// Canvas's own short line. Goes behind whatever is queued and joins an open reply.
    case aside
    /// A result, failure, permission question or loop narration the person did not ask for at that moment.
    case announcement(Urgency)
    case taskEvent(Urgency)

    public var urgency: Urgency? {
        switch self {
        case .reply, .aside: return nil
        case let .announcement(urgency), let .taskEvent(urgency): return urgency
        }
    }

    /// Decides the engine under contention (`SpeechRoutePolicy`).
    public var playback: PlaybackKind {
        switch self {
        case .announcement: return .announcement
        case .reply, .aside, .taskEvent: return .reply
        }
    }

    /// An announcement runs as its own reply and closes it; the others join the open session and leave closing to its opener.
    public var closesReply: Bool {
        if case .announcement = self { return true }
        return false
    }
}

/// Where the view should move: `offset` characters from the start of its chunk, fired at the speaking rate.
public struct Cue: Sendable, Equatable {
    public let offset: Int
    public let address: Address
    /// A walk step. Presentation-skill islands ignore other voice cues so a passing mention cannot scroll them.
    public let walk: Bool

    public init(offset: Int, address: Address, walk: Bool = false) {
        self.offset = offset
        self.address = address
        self.walk = walk
    }
}

/// Text to say, as the parts it is queued in. Carries no cues; those come only from the voice model's markers.
public struct Utterance: Sendable, Equatable {
    public let parts: [SpeechChunk]
    /// Who can cut this utterance alone (`SpeechQueue.cancel(owner:)`); `nil` for nobody.
    public let owner: String?

    public init(parts: [SpeechChunk], owner: String? = nil) {
        self.parts = parts
        self.owner = owner
    }

    /// Text longer than `partCharacterLimit` is split at sentence ends, since the queue would cut its last sentence.
    public init(_ text: String, owner: String? = nil) {
        self.init(parts: Self.sentenceParts(text).map { SpeechChunk(text: $0, isMidSentence: false) }, owner: owner)
    }

    /// Above this, the speech queue cuts a part at its last sentence end.
    public static let partCharacterLimit = 320

    /// Splits at ". ", "? ", "! " into parts under `limit`. A single longer sentence stays whole (the queue clips it).
    public static func sentenceParts(_ text: String, limit: Int = partCharacterLimit) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return [text] }
        var sentences: [String] = []
        var current = ""
        let characters = Array(trimmed)
        for (index, character) in characters.enumerated() {
            current.append(character)
            if ".?!".contains(character), index + 1 == characters.count || characters[index + 1] == " " {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        let tail = current.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { sentences.append(tail) }
        var parts: [String] = []
        var part = ""
        for sentence in sentences {
            if part.isEmpty {
                part = sentence
            } else if part.count + 1 + sentence.count <= limit {
                part += " " + sentence
            } else {
                parts.append(part)
                part = sentence
            }
        }
        if !part.isEmpty { parts.append(part) }
        return parts.isEmpty ? [text] : parts
    }

    public var text: String { parts.map(\.text).joined(separator: " ") }
}

/// What the person heard of an utterance. History records it; a walk pauses at `lastFullyPlayed`.
public struct Heard: Sendable, Equatable {
    public struct Chunk: Sendable, Equatable {
        public enum Playback: Sendable, Equatable {
            case complete
            /// Some of it may have played, then it was stopped.
            case cut
            /// Never reached the player, or nothing reported on it.
            case notPlayed
        }

        public let text: String
        public let playback: Playback
        public let playedText: String
    }

    public let chunks: [Chunk]
    /// True when the player estimated from played time (Bicycle Cloud has no per-text timing); chunks and `text` are estimates too.
    public let isEstimate: Bool
    public let playedSeconds: Double?
    public let text: String

    public var sent: String { chunks.map(\.text).joined(separator: " ") }

    public var wasCut: Bool { chunks.contains { $0.playback != .complete } }

    /// Last chunk of the unbroken fully-played run from the first; `nil` when the first was cut.
    public var lastFullyPlayed: Int? {
        let run = chunks.prefix { $0.playback == .complete }.count
        return run == 0 ? nil : run - 1
    }

    public var lastFullyPlayedText: String? { lastFullyPlayed.map { chunks[$0].text } }

    /// Reports in queue order, then texts queued and never reported on.
    public init(playbacks: [UtterancePlayback], unreported: [String] = []) {
        self.init(parts: playbacks.map { ($0.text, $0) } + unreported.map { ($0, nil) })
    }

    public init(parts: [(text: String, playback: UtterancePlayback?)]) {
        chunks = parts.map { text, playback in
            guard let playback else { return Chunk(text: text, playback: .notPlayed, playedText: "") }
            let full = playback.outcome == .complete
                || (playback.framesGenerated > 0 && playback.framesPlayed >= playback.framesGenerated)
            return full
                ? Chunk(text: text, playback: .complete, playedText: text)
                : Chunk(text: text, playback: .cut, playedText: playback.playedPrefix)
        }
        // Own chunks only: a time estimate covers the whole streaming session, which can hold other utterances.
        let reports = parts.compactMap(\.playback)
        isEstimate = reports.contains { $0.isEstimated || $0.heard != nil }
        let frames = reports.reduce(0) { $0 + $1.framesPlayed }
        playedSeconds = frames > 0
            ? Double(frames) * Double(UtterancePlayback.frameMilliseconds) / 1000 : nil
        text = chunks.map(\.playedText).filter { !$0.isEmpty }.joined(separator: " ")
    }
}

/// The one door for speech.
public protocol Speaker: Sendable {
    /// Returns once its audio has ended, played out or cut.
    func say(_ utterance: Utterance, as kind: SpeechKind) async -> Heard

    /// `proceed` is asked once the floor is granted; false queues nothing and every part is heard as not played.
    func say(_ utterance: Utterance, as kind: SpeechKind, onPartStarted: (@Sendable (Int) -> Void)?,
             proceed: (@Sendable () async -> Bool)?) async -> Heard

    func cancelSpeech(owner: String) async
}

extension Speaker {
    /// Default: each part counts as started when handed over.
    public func say(_ utterance: Utterance, as kind: SpeechKind, onPartStarted: (@Sendable (Int) -> Void)?,
                    proceed: (@Sendable () async -> Bool)?) async -> Heard {
        if let proceed, !(await proceed()) { return Heard(parts: utterance.parts.map { ($0.text, nil) }) }
        utterance.parts.indices.forEach { onPartStarted?($0) }
        return await say(utterance, as: kind)
    }

    public func cancelSpeech(owner: String) async {}
}
