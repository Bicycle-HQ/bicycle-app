import Foundation
import Base

/// Turns model text deltas into speakable `SpeechChunk`s: the first leaves early on length, later
/// ones on sentence ends.
public struct SpeechChunker: Sendable {
    private var buffer = ""
    private let firstChunkCharacters: Int
    private let maximumCharacters: Int

    /// `.token` and `.word` bypass the length/sentence regimes entirely (see `accept`).
    private let granularity: SpeechGranularity

    /// Word mode cuts through `SpeechHoldBack`, which keeps spans `SpokenText` matches across spaces whole.
    private var holdBack: SpeechHoldBack?

    private var hasEmittedFirstChunk = false

    /// `maximumCharacters`: past this with no terminator, cut at a word boundary.
    public init(
        firstChunkCharacters: Int = 80,
        maximumCharacters: Int = 180,
        granularity: SpeechGranularity = .adaptive
    ) {
        self.firstChunkCharacters = firstChunkCharacters
        self.maximumCharacters = maximumCharacters
        self.granularity = granularity
        self.holdBack = granularity == .word ? SpeechHoldBack() : nil
    }

    public static let noEarlyCut = Int.max

    /// Higher than the system voice's 180: PocketTTS chunks anything anyway, and a low valve would split ordinary sentences.
    public static let pocketOverflowCharacters = 400

    /// `.pocket` gets whole sentences only: PocketTTS appends a full stop to any fragment.
    /// `.bicycle` gets words through `SpeechHoldBack`.
    public init(settings: VoiceTuningSettings, maximumCharacters: Int = 180) {
        self.init(config: Self.config(settings: settings, maximumCharacters: maximumCharacters))
    }

    public init(config: SpokenFilterConfig.Chunker) {
        self.init(firstChunkCharacters: config.firstChunkCharacters ?? Self.noEarlyCut,
                  maximumCharacters: config.maximumCharacters ?? Int.max,
                  granularity: config.granularity)
    }

    public static func config(settings: VoiceTuningSettings, maximumCharacters: Int = 180) -> SpokenFilterConfig.Chunker {
        func limit(_ value: Int) -> Int? { value == Int.max ? nil : value }
        // An explicit granularity overrides the per-engine policy so a person can hear what the automatic choice costs.
        switch settings.speechGranularity {
        case .token, .word:
            return .init(granularity: settings.speechGranularity, firstChunkCharacters: nil, maximumCharacters: nil)
        case .sentence:
            return .init(granularity: .adaptive, firstChunkCharacters: nil,
                         maximumCharacters: Self.pocketOverflowCharacters)
        case .adaptive:
            break
        }

        switch settings.ttsEngine {
        case .bicycle:
            return .bicycle
        case .system:
            return .init(granularity: .adaptive, firstChunkCharacters: limit(settings.firstChunkCharacters),
                         maximumCharacters: limit(maximumCharacters))
        case .pocket:
            return .init(granularity: .adaptive, firstChunkCharacters: nil,
                         maximumCharacters: Self.pocketOverflowCharacters)
        }
    }

    public mutating func accept(_ delta: String) -> [SpeechChunk] {
        if var stage = holdBack {
            let pieces = stage.accept(delta)
            holdBack = stage
            return pieces.map { SpeechChunk(text: $0, isMidSentence: !endsOnTerminator($0)) }
        }

        buffer = Self.speakableText(buffer + delta)
        var out: [SpeechChunk] = []

        // Cut on arrival: `isMidSentence` depends only on whether the piece ends on a terminator.
        switch granularity {
        case .token:
            let piece = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = ""
            guard !piece.isEmpty else { return [] }
            return [SpeechChunk(text: piece, isMidSentence: !endsOnTerminator(piece))]
        case .word, .sentence, .adaptive:
            break
        }

        // A buffered sentence end leaves whole first, never a length cut inside it.
        while let sentence = takeSentence() {
            out.append(SpeechChunk(text: sentence, isMidSentence: false))
            hasEmittedFirstChunk = true
        }

        // The early cut: nothing spoken yet and the buffer reached the first-chunk threshold.
        if !hasEmittedFirstChunk, buffer.count >= firstChunkCharacters,
           let text = takeAtWordBoundary(limit: firstChunkCharacters) {
            out.append(SpeechChunk(text: text, isMidSentence: true))
            hasEmittedFirstChunk = true
        }

        // Overflow valve: a run with no terminator must not withhold audio forever.
        while buffer.count > maximumCharacters, let text = takeAtWordBoundary(limit: maximumCharacters) {
            out.append(SpeechChunk(text: text, isMidSentence: true))
            hasEmittedFirstChunk = true
        }

        return out
    }

    /// Computed on a copy; read only when a cue arrives, never per delta.
    public var bufferedCount: Int {
        var copy = self
        return copy.flush()?.text.count ?? 0
    }

    /// Includes the trailing space so a cue points at the next word, not the space before it.
    public var cuePosition: Int {
        let held = bufferedCount
        guard held > 0, holdBack == nil, buffer.last?.isWhitespace == true else { return held }
        return held + 1
    }

    /// Always terminal prosody, so a truncated reply does not trail off as though more is coming.
    public mutating func flush() -> SpeechChunk? {
        if var stage = holdBack {
            let tail = stage.flush()
            holdBack = stage
            return tail.map { SpeechChunk(text: $0, isMidSentence: false) }
        }
        let tail = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = ""
        guard !tail.isEmpty else { return nil }
        return SpeechChunk(text: tail, isMidSentence: false)
    }

    /// A terminator at the buffer's last character is pending: "It took 3." may continue "8
    /// seconds.". `flush()` resolves what is left.
    private mutating func takeSentence() -> String? {
        let terminators: Set<Character> = [".", "!", "?"]
        var index = buffer.startIndex
        while index < buffer.endIndex {
            let character = buffer[index]
            let next = buffer.index(after: index)
            if terminators.contains(character), next != buffer.endIndex, buffer[next].isWhitespace {
                let sentence = String(buffer[..<next]).trimmingCharacters(in: .whitespacesAndNewlines)
                // A bare list number goes out with its item, or the speaker says "one." into a pause.
                if Self.isBareListNumber(sentence) {
                    index = next
                    continue
                }
                buffer = String(buffer[next...])
                return sentence.isEmpty ? nil : sentence
            }
            index = next
        }
        return nil
    }

    /// Collapses whitespace and drops a leading space: Nari's tokenizer rejects a first fragment
    /// that opens with whitespace. Keeps one trailing separator.
    public static func speakableText(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var pendingSpace = false
        for character in text {
            guard !character.isWhitespace else {
                pendingSpace = !out.isEmpty
                continue
            }
            if pendingSpace {
                out.append(" ")
                pendingSpace = false
            }
            out.append(character)
        }
        if pendingSpace { out.append(" ") }
        return out
    }

    private static func isBareListNumber(_ sentence: String) -> Bool {
        guard let last = sentence.last, last == "." || last == ")" else { return false }
        let digits = sentence.dropLast()
        return !digits.isEmpty && digits.allSatisfy(\.isNumber)
    }

    private func endsOnTerminator(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?"
    }

    private mutating func takeAtWordBoundary(limit: Int) -> String? {
        guard buffer.count >= limit else { return nil }
        let cutoff = buffer.index(buffer.startIndex, offsetBy: limit)
        guard let space = buffer[..<cutoff].lastIndex(of: " ") else { return nil }
        let chunk = String(buffer[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
        buffer = String(buffer[buffer.index(after: space)...])
        return chunk.isEmpty ? nil : chunk
    }
}
