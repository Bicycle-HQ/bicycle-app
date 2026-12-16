import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// A reply's streaming session waits for per-utterance playback before it; the Stop toggle cuts a confirmation
// question; a reply stopped by a queued reply's close carries its own played seconds; an empty next reply's
// end clears its hold target.
struct Wave3FollowupTests {

    typealias Rig = HeldNudgeFixRoundTests.Rig
    typealias FixPlayer = HeldNudgeFixRoundTests.FixPlayer
    typealias MixedPlayer = HeldNudgeFixRound4Tests.MixedPlayer

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var raised = false
        func raise() { lock.lock(); raised = true; lock.unlock() }
        var value: Bool { lock.lock(); defer { lock.unlock() }; return raised }
    }

    static func text(_ text: String) -> TTSTextFrame {
        HeldNudgeFixRoundTests.text(text)
    }

    // MARK: - Item 1: no session opens over per-utterance playback

    @Test("1: a reply's session does not open while the reply before it plays per utterance")
    func sessionWaitsForPerUtterancePlayback() async {
        let player = MixedPlayer()
        let queue = SpeechQueue(player: player)
        // Reply A: the session is refused (a model still loading), so it plays per utterance, held until released.
        await queue.enqueue(SpeechChunk(text: "Reply A.", isMidSentence: false), owner: nil)
        await queue.finishReply()
        #expect(await waitUntil(2) { player.playing == 1 })
        // Reply B: the player would open a session now.
        let opened = Flag()
        await queue.enqueue(SpeechChunk(text: "Reply B.", isMidSentence: false), owner: nil,
                            onStart: { opened.raise() })
        try? await Task.sleep(for: .milliseconds(50))
        #expect(!opened.value, "reply B's session opened over reply A's audio")
        player.release()
        #expect(await waitUntil(2) { opened.value }, "reply B opens once reply A has played")
    }

    // MARK: - Item 2: Stop cuts a confirmation question

    @Test("2: the Stop button cuts the reply while a confirmation question is speaking")
    func stopCutsConfirmationQuestion() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.apply(.confirming(ConfirmationPrompt(brief: "Delete the branch")))
        #expect(presentation.stopCutsReply)
    }

    // MARK: - Item 3: a lost close's reply keeps its own seconds

    @Test("3: a reply stopped by a queued reply's close carries its own played seconds")
    func lostCloseCarriesOwnSeconds() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Answer one."))
        await rig.send(Self.text("Answer one."))
        await rig.end()
        // 5 frames of reply one were heard (0.4 s), then the queue alone is cut: reply one's close is dropped.
        rig.player.report(first: 1, frames: 5)
        await rig.queue.interrupt()
        await rig.queue.enqueue(SpeechChunk(text: "A notice.", isMidSentence: false), owner: "notice")

        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Next answer."))
        await rig.send(Self.text("Next answer."))
        await rig.end()
        rig.player.playOut(frames: 10)
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 2 })
        let first = await rig.recorder.stoppedUp.first?.playedSeconds
        #expect(abs((first ?? -1) - 0.4) < 0.001, "reply one's stop carried \(String(describing: first))")
    }

    // MARK: - Item 4: an empty next reply's end clears its target
}
