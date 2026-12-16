import Base
import Compose
import Foundation
import RuntimeCore
import Stage

/// The voice pipeline's text stages as one pure value; each returned string is one `input_text.append`. Must stay in step with `ReplyProcessor`, `CueProcessor` and `SpeechChunkerProcessor`.
public struct SpokenTextPipeline: Sendable {
    private var filter: SpokenReplyFilter
    private var shaped: ShapedSpeech?
    private var cues = CueStream()
    private var chunker: SpeechChunker
    private var textBlockOpen = false
    private var toolsNamed: [String] = []

    public init(config: SpokenFilterConfig) {
        filter = SpokenReplyFilter(speaking: true, canRecall: config.canRecall,
                                   holdsUnspokenTail: config.holdsUnspokenTail)
        shaped = config.shaped ? ShapedSpeech(config: config) : nil
        chunker = SpeechChunker(config: config.chunker)
        // A table moves cue frames and never changes the text.
        _ = cues.replyStarted()
    }

    public mutating func feed(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        textBlockOpen = true
        return downstream(filter.text(delta, shaped: &shaped))
    }

    public mutating func toolCall(_ name: String) -> [String] {
        toolsNamed.append(name)
        return outcome(filter.toolNamed(name, shaped: &shaped))
    }

    /// After a recall nothing of the reply's end is spoken: the Mac speaks the rest after the recall's second request.
    public mutating func finish() -> [String] {
        var out: [String] = []
        if textBlockOpen {
            textBlockOpen = false
            out += downstream(filter.textBlockEnded(shaped: &shaped))
        }
        for name in toolsNamed { out += outcome(filter.toolNamed(name, shaped: &shaped)) }
        out += downstream(filter.settle(shaped: &shaped))
        out += downstream(filter.streamEnded(shaped: &shaped))
        if !filter.recallNamed, let tail = shaped?.finish(), !tail.isEmpty {
            out += downstream([.speak(tail), .blockEnded])
        }
        out += sequences(cues.replyEnded())
        out += sequences(chunker.flush())
        return out
    }

    // MARK: - Downstream

    private mutating func outcome(_ outcome: SpokenReplyFilter.ToolOutcome) -> [String] {
        switch outcome {
        case .ignored: []
        case let .settled(steps): downstream(steps)
        case let .recall(_, blockEnded): blockEnded ? downstream(filter.blockEnd(shaped: &shaped)) : []
        }
    }

    private mutating func downstream(_ steps: [SpokenReplyFilter.Step]) -> [String] {
        var out: [String] = []
        for step in steps {
            switch step {
            case let .speak(text):
                out += sequences(cues.feed(text))
            case .present:
                continue
            case .blockEnded:
                out += sequences(cues.blockEnded())
                out += sequences(chunker.flush())
            }
        }
        return out
    }

    private mutating func sequences(_ outputs: [CueStream.Output]) -> [String] {
        var out: [String] = []
        for case let .text(value) in outputs { out += sequences(chunker.accept(value)) }
        return out
    }

    private func sequences(_ chunks: [SpeechChunk]) -> [String] {
        chunks.compactMap(Self.sequenceText)
    }

    private func sequences(_ chunk: SpeechChunk?) -> [String] {
        chunk.flatMap(Self.sequenceText).map { [$0] } ?? []
    }

    public static func sequenceText(_ chunk: SpeechChunk) -> String? {
        guard let spoken = SpeechQueue.spokenText(for: chunk) else { return nil }
        let text = SpeechChunker.speakableText(spoken)
        return text.isEmpty ? nil : text
    }
}
