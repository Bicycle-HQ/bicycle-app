import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// `interrupt` cuts what is playing and speaks now; `waitForPause` waits for the person and the current reply
// to finish; `showOnly` is never said.
@Suite("QueueSpeaker: notices by urgency")
struct NoticeUrgencyTests {

    @Test("U1: an interrupt notice cuts the line that is playing and is said next")
    func interruptCutsPlayingLine() async {
        let player = RecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let reply = await speaker.start(Utterance("A long reply that is still playing."), as: .reply)
        #expect(await waitUntil(2) { await player.played == ["A long reply that is still playing."] })

        let alert = Task { await speaker.start(Utterance("CI failed."), as: .announcement(.interrupt)) }
        #expect(await waitUntil(2) { await player.played.last == "CI failed." },
                "the interrupt notice plays without waiting for the reply")
        #expect(await player.cancelled >= 1, "the playing line was cut")
        // Released first, so a reply that was not cut plays out instead of holding the test.
        await player.release()
        _ = await alert.value
        await player.release()
        let heard = await reply.heard()
        #expect(heard.wasCut)
    }

    @Test("U2: a showOnly notice is never played, and settles as not played")
    func showOnlyNeverPlays() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speaking = await speaker.start(Utterance("Restyled the chart."), as: .announcement(.showOnly))
        let heard = await speaking.heard()
        #expect(await player.enqueued.isEmpty)
        #expect(await player.began == 0)
        #expect(heard.chunks.map(\.playback) == [.notPlayed])
    }

    @Test("U3: a waitForPause notice is held while the person speaks and while their reply is open")
    func waitForPauseHeldWhilePersonSpeaks() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.personStartedSpeaking()
        #expect(speaker.isPersonSpeaking)
        let notice = Task { await speaker.start(Utterance("The agent finished."), as: .announcement(.waitForPause)) }
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 1 })
        #expect(await player.enqueued.isEmpty, "never cuts the person off")

        // Their turn ends and its reply takes the floor before they are heard to stop: still held.
        speaker.claimFloor(turn: UUID())
        speaker.personStoppedSpeaking()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await player.enqueued.isEmpty, "the reply is still to come")
        speaker.replyOpened(turn: nil)
        speaker.releaseFloor()
        _ = await notice.value
        #expect(await player.enqueued.map(\.text) == ["The agent finished."])
    }

    @Test("U4: the person stopping speaking with no reply pending frees a held notice")
    func personStoppingFreesNotice() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.personStartedSpeaking()
        let notice = Task { await speaker.start(Utterance("Done."), as: .taskEvent(.waitForPause)) }
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 1 })
        // A reply ending while the person speaks does not free it.
        speaker.releaseFloor()
        try? await Task.sleep(for: .milliseconds(60))
        #expect(await player.enqueued.isEmpty)
        speaker.personStoppedSpeaking()
        _ = await notice.value
        #expect(await player.enqueued.map(\.text) == ["Done."])
    }

    @Test("U5: FloorClaim marks the person speaking from their first word to their stop")
    func floorClaimTracksPerson() async {
        let speaker = QueueSpeaker(queue: SpeechQueue(player: StreamingRecordingPlayer()))
        let claim = FloorClaim(speaker: speaker)
        let push = Push { _, _ in }
        _ = await claim.process(UserStartedSpeakingFrame(), push: push)
        #expect(speaker.isPersonSpeaking)
        _ = await claim.process(UserStoppedSpeakingFrame(reason: .silence), push: push)
        #expect(!speaker.isPersonSpeaking)
    }

    @Test("U6: three waiting notices are said one each, in the order they arrived")
    func threeNoticesInOrder() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.claimFloor(turn: UUID())
        // Each queued only after the one before it is waiting, as the event sink hands them over.
        let first = Task { await speaker.start(Utterance("One."), as: .announcement(.waitForPause)) }
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 1 })
        speaker.releaseFloor()
        _ = await first.value
        _ = await speaker.start(Utterance("Two."), as: .announcement(.waitForPause))
        _ = await speaker.start(Utterance("Three."), as: .announcement(.waitForPause))
        // Queued is not yet handed to the player: wait for all three.
        #expect(await waitUntil(2) { await player.enqueued.count == 3 })
        #expect(await player.enqueued.map(\.text) == ["One.", "Two.", "Three."])
    }
}
