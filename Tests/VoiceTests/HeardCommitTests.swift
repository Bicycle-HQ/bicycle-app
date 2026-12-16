import Foundation
import Testing
@testable import Base
@testable import Compose
@testable import Stage
@testable import TestSupport

// On Bicycle a whole reply plays as one audio session, so the box gets one `SpokenTextFrame` carrying only
// the first chunk ("Let").
struct HeardCommitTests {
    private let fullReply = "Let me walk you through the seed budget, which is fifty thousand and has not moved since August."

    @Test("a Bicycle reply superseded mid-playback commits the whole reply marked at the heard estimate, not the first word")
    func supersededBicycleReplyCommitsHeardEstimate() async {
        let store = ConversationHistoryStore()
        let cut = SpeechQueue.InterruptedSpeech(kind: .reply, playbacks: [
            UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: fullReply), outcome: .cut,
                              framesGenerated: 150, framesPlayed: 100,
                              heard: HeardEstimate(playedSeconds: 8.0, text: "Let me walk you through the seed budget,")),
        ])
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { cut })

        await replies.observe(LLMTextFrame(delta: fullReply))
        await replies.observe(SpokenTextFrame(text: "Let"))
        await replies.interrupted(reason: .superseded)

        let last = await store.messages.last
        #expect(last?.role == .assistant)
        #expect(last?.text == "Let me walk you through the seed budget, [not heard from here] which is fifty thousand and has not moved since August.",
                "got \(last?.text ?? "nothing")")
    }

    @Test("a reply whose playback completed commits the full text when a stop arrives before TTSStopped")
    func completedPlaybackCommitsFullText() async {
        let store = ConversationHistoryStore()
        // Nothing streaming was open at the interrupt: the queue reports no cut.
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { nil })

        await replies.observe(LLMTextFrame(delta: fullReply))
        await replies.observe(LLMResponseEndFrame(stopReason: "end_turn"))
        await replies.observe(SpokenTextFrame(text: "Let"))
        await replies.observe(UtterancePlayedFrame(playback: UtterancePlayback(
            tag: UtteranceTag(id: 1, owner: nil, text: fullReply), outcome: .complete,
            framesGenerated: 150, framesPlayed: 150)))
        await replies.interrupted(reason: .stopped)

        let last = await store.messages.last
        #expect(last?.role == .assistant)
        #expect(last?.text == fullReply, "got \(last?.text ?? "nothing")")
    }

    @Test("a stop on a per-chunk engine with no estimate marks the whole reply after the spoken prefix")
    func stopWithoutEstimateCommitsSpokenPrefix() async {
        let store = ConversationHistoryStore()
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { nil })

        await replies.observe(LLMTextFrame(delta: "The seed budget is fifty. It has not moved."))
        await replies.observe(SpokenTextFrame(text: "The seed budget is fifty. "))
        await replies.interrupted(reason: .stopped)

        let last = await store.messages.last
        #expect(last?.role == .assistant)
        #expect(last?.text == "The seed budget is fifty. [not heard from here] It has not moved.", "got \(last?.text ?? "nothing")")
    }
}

struct NotHeardMarkerTests {
    @Test("a Bicycle reply cut at about 40% keeps the whole reply and marks the cut at a word boundary")
    func bicycleCutAtFortyPercentMarksTheWordBoundary() async {
        let store = ConversationHistoryStore()
        let fullText = "The island is going to the board in a moment with the details."
        // Bicycle: one word per chunk, and an estimate built from the chunks joined without spaces, cut
        // mid-word at 20 of 50 letters.
        let words = fullText.split(separator: " ").map(String.init)
        var playbacks = words.enumerated().map { index, word in
            UtterancePlayback(tag: UtteranceTag(id: index + 1, owner: nil, text: word), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 0)
        }
        playbacks[0] = UtterancePlayback(tag: UtteranceTag(id: 1, owner: nil, text: words[0]), outcome: .cut,
                                         framesGenerated: 10, framesPlayed: 10,
                                         heard: HeardEstimate(playedSeconds: 4.0, text: "Theislandisgoingtoth"))
        let cut = SpeechQueue.InterruptedSpeech(kind: .reply, playbacks: playbacks)
        let replies = SpokenReplyHistory(store: store, interruptedSpeech: { cut })

        await replies.observe(LLMTextFrame(delta: fullText))
        await replies.observe(SpokenTextFrame(text: "The"))
        await replies.interrupted(reason: .bargeIn)

        let last = await store.messages.last
        #expect(last?.role == .assistant)
        #expect(last?.text == "The island is going to [not heard from here] the board in a moment with the details.",
                "got \(last?.text ?? "nothing")")
        #expect(last?.text.replacingOccurrences(of: " [not heard from here] ", with: " ") == fullText)
    }
}
