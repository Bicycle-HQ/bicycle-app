import Foundation
import Base
import Compose
import PerceiveCore
import Stage

/// Starts and ends each utterance at once, so `SpeakerSink` reports the same frames as for a spoken reply.
public struct SilentUtterancePlayer: UtterancePlaying {
    public init() {}
    public func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        onStart()
    }
    public func cancelCurrent() async {}
}

// MARK: - The chain

public enum VoiceChain {
    public struct AudioHead {
        public let microphone: any FrameProcessor
        public let vad: any FrameProcessor
        public let interruption: any FrameProcessor
        public let asr: any FrameProcessor
        public let anchor: (any FrameProcessor)?
        public init(microphone: any FrameProcessor, vad: any FrameProcessor,
                    interruption: any FrameProcessor, asr: any FrameProcessor,
                    anchor: (any FrameProcessor)?) {
            self.microphone = microphone
            self.vad = vad
            self.interruption = interruption
            self.asr = asr
            self.anchor = anchor
        }
    }

    /// The text-only pipeline gets its own silent queue, never the shared one, so nothing it says is voiced.
    public static func speakerQueue(textOnly: Bool, shared: SpeechQueue?,
                                    player: any UtterancePlaying) -> SpeechQueue {
        if textOnly { return SpeechQueue(player: SilentUtterancePlayer(), silent: true) }
        return shared ?? SpeechQueue(player: player)
    }

    /// One place, so the voice tests run the wiring the app does.
    public static func wireSpeechProbes(_ interruption: InterruptionController, queue: SpeechQueue,
                                        history: ConversationHistoryStore?) async {
        if let history {
            await interruption.setReplyPending { history.hasPendingSpokenReplyNow }
        }
        // Announcements and loop narration send no `TTSStartedFrame`; the queue says when they play.
        await interruption.setSpeechPlaying { queue.isPlayingNow }
        // Talking over a drained reply is a new turn, not a barge-in.
        await interruption.setReplyDrained { queue.replyDrainedNow }
        // Canvas's own reply leaking into the mic passes the VAD-and-words gate; this tells it apart.
        if history != nil {
            await interruption.setOwnSpeech { queue.recentSpeech.verdict(heard: $0, startedAt: $1, source: .partial) }
        }
    }

    /// `audio == nil` is the text-only pipeline: its turns enter at the aggregator.
    public static func stages(audio: AudioHead?,
                              body: [(String, any FrameProcessor)]) -> [(String, any FrameProcessor)] {
        var stages: [(String, any FrameProcessor)] = []
        if let audio {
            stages += [
                ("microphone", audio.microphone),
                ("vad", audio.vad),
                ("interruption", audio.interruption),
                ("asr", audio.asr),
            ]
            if let anchor = audio.anchor { stages.append(("anchor", anchor)) }
        }
        return stages + body
    }
}
