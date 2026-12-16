import Foundation
import Base

/// Emits `TTSTextFrame`s with the show cues whose words begin in them. `chunker.accept` is
/// synchronous, so a reset mid-delivery cannot corrupt the buffer.
public actor SpeechChunkerProcessor: FrameProcessor {
    private var chunker: SpeechChunker
    private let makeChunker: @Sendable () -> SpeechChunker
    private var cues = PendingCues()
    private let trace: @Sendable (String) -> Void

    public init(makeChunker: @escaping @Sendable () -> SpeechChunker = { SpeechChunker() },
                trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.makeChunker = makeChunker
        self.chunker = makeChunker()
        self.trace = trace
    }

    public func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let text as LLMTextFrame:
            let frames = chunker.accept(text.delta).map(spoken)
            for frame in frames {
                await push(frame)
            }
            return .consumed

        case let cue as CueFrame:
            // Recorded at the chunker's own position, never at `cue.offset` (see `PendingCues`).
            guard case let .show(address) = cue.kind else {
                // Flush buffered words ahead of a hold, or `SpeakerSink` would hold them with the nudge.
                if let tail = chunker.flush().map(spoken) { await push(tail) }
                return .pass
            }
            cues.add(address, held: chunker.cuePosition, walk: cue.walk)
            return .consumed

        case is LLMTextBlockEndFrame:
            // A pending sentence must not wait for a tool call. Consumed: the reply is not over.
            let blockTail = flushTail(at: "text block end")
            if let blockTail { await push(blockTail) }
            return .consumed

        case is LLMResponseEndFrame:
            // A trailing `.`/`!`/`?` is held back (it may become "3.8"). Runs for every end, errors
            // included, so a dying stream still speaks what it had.
            let replyTail = flushTail(at: "reply end")
            if let replyTail { await push(replyTail) }
            // Forwarded: `SpeakerSink` needs it to know the reply is over.
            return .pass

        case is ConfirmationRequestFrame:
            // A confirmation brief cuts the text stream off; flush or the pending sentence is never spoken.
            let briefTail = flushTail(at: "confirmation request")
            if let briefTail { await push(briefTail) }
            return .pass

        default:
            return .pass
        }
    }

    /// Destroys the tail: the user asked for silence. Replaces `chunker` outright, the pattern `interrupted(push:)` asks for.
    public func interrupted(push: Push) async {
        chunker = makeChunker()
        cues = PendingCues()
    }

    private func spoken(_ chunk: SpeechChunk) -> TTSTextFrame {
        TTSTextFrame(chunk: chunk, cues: cues.attach(to: chunk.text))
    }

    /// A cue still pending must not slide onto the next block's first chunk. Synchronous.
    private func flushTail(at boundary: String) -> TTSTextFrame? {
        let tail = chunker.flush().map(spoken)
        let dropped = cues.dropAll()
        if dropped > 0 { trace("cue dropped n=\(dropped) at \(boundary)") }
        return tail
    }
}
