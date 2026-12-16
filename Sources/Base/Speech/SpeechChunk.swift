import Foundation

/// One speakable unit plus whether it ends a sentence; PocketTTS otherwise capitalises, punctuates and pads fragments.
public struct SpeechChunk: Sendable, Equatable {
    public let text: String
    /// True when the sentence continues in the next chunk. `false` gets PocketTTS's sentence-end treatment.
    public let isMidSentence: Bool

    public init(text: String, isMidSentence: Bool) {
        self.text = text
        self.isMidSentence = isMidSentence
    }
}

public extension SpeechChunk {

    /// A wordless pause before anything Canvas says on its own initiative. Played as local silence, never sent to a TTS engine.
    static let beat = SpeechChunk(text: ".", isMidSentence: false)

    /// Idempotent: announcement paths converge, and two beats read as a hang. Empty in, empty out.
    static func withLeadingBeat(_ chunks: [SpeechChunk]) -> [SpeechChunk] {
        guard let first = chunks.first, first != beat else { return chunks }
        return [beat] + chunks
    }
}
