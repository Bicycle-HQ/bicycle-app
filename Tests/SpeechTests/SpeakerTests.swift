import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// S1: `Speaker` is the one door for speech.

@Suite("Heard: what played, and where it was cut")
struct HeardTests {

    private static func tag(_ id: Int, _ text: String) -> UtteranceTag {
        UtteranceTag(id: id, owner: nil, text: text)
    }

    @Test("a cut after two whole chunks names the second as the last one heard in full")
    func cutAfterTwoChunks() {
        let heard = Heard(playbacks: [
            UtterancePlayback(tag: Self.tag(1, "First step."), outcome: .complete,
                              framesGenerated: 10, framesPlayed: 10),
            UtterancePlayback(tag: Self.tag(2, "Second step."), outcome: .complete,
                              framesGenerated: 10, framesPlayed: 10),
            UtterancePlayback(tag: Self.tag(3, "Third step here."), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 5),
        ])
        #expect(heard.wasCut)
        #expect(!heard.isEstimate)
        #expect(heard.lastFullyPlayed == 1)
        #expect(heard.lastFullyPlayedText == "Second step.")
        #expect(heard.chunks.map(\.playback) == [.complete, .complete, .cut])
        #expect(heard.text == "First step. Second step. Third st")
        #expect(heard.sent == "First step. Second step. Third step here.")
    }

    @Test("chunks that never reported count as not played, after the ones that did")
    func unreportedChunksAreNotPlayed() {
        let heard = Heard(
            playbacks: [UtterancePlayback(tag: Self.tag(1, "One."), outcome: .complete)],
            unreported: ["Two."])
        #expect(heard.wasCut)
        #expect(heard.chunks.map(\.playback) == [.complete, .notPlayed])
        #expect(heard.lastFullyPlayed == 0)
        #expect(heard.text == "One.")
    }

    @Test("a reply that played out is not cut, and what played is what was sent")
    func playedOut() {
        let heard = Heard(playbacks: [
            UtterancePlayback(tag: Self.tag(1, "One."), outcome: .complete),
            UtterancePlayback(tag: Self.tag(2, "Two."), outcome: .complete),
        ])
        #expect(!heard.wasCut)
        #expect(heard.text == heard.sent)
        #expect(heard.lastFullyPlayed == 1)
    }

    @Test("a time-estimated cut (Bicycle) is marked estimated and uses the estimate's text")
    func bicycleEstimate() {
        let estimate = HeardEstimate(playedSeconds: 1.2, text: "First step. Sec")
        let heard = Heard(playbacks: [
            UtterancePlayback(tag: Self.tag(1, "First step."), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 10, heard: estimate),
            UtterancePlayback(tag: Self.tag(2, "Second step."), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 3, heard: estimate),
        ])
        #expect(heard.isEstimate)
        #expect(heard.wasCut)
        // The text is built from this utterance's own chunks: 3 of 10 frames of "Second step." is its first
        // four characters.
        #expect(heard.text == "First step. Seco")
        // Every estimated frame of the first text played: it counts as heard in full, so a walk would pause after it.
        #expect(heard.lastFullyPlayed == 0)
        #expect(heard.chunks.map(\.playback) == [.complete, .cut])
    }

    @Test("a Bicycle utterance that played out is still marked estimated")
    func bicycleCompleteIsEstimated() {
        let heard = Heard(playbacks: [
            UtterancePlayback(tag: Self.tag(1, "All of it."), outcome: .complete,
                              framesGenerated: 10, framesPlayed: 10, isEstimated: true),
        ])
        #expect(heard.isEstimate)
        #expect(!heard.wasCut)
        #expect(heard.text == "All of it.")
    }

    @Test("an aside that joined a Bicycle reply hears its own text, not the whole reply's estimate")
    func bicycleAsideUsesItsOwnChunks() {
        // The session-wide estimate covers the model's reply in front of the aside; the aside's Heard must
        // not take that text as its own.
        let estimate = HeardEstimate(playedSeconds: 3.0, text: "The model said this. Two")
        let heard = Heard(playbacks: [
            UtterancePlayback(tag: Self.tag(7, "Two words."), outcome: .cut,
                              framesGenerated: 10, framesPlayed: 5,
                              heard: estimate, isEstimated: true),
        ])
        #expect(heard.isEstimate)
        #expect(heard.text == "Two w")
        #expect(heard.playedSeconds == 0.4, "5 frames of 80 ms, this utterance's own")
    }

    @Test("nothing reported and nothing sent is an empty, uncut Heard")
    func nothing() {
        let heard = Heard(playbacks: [])
        #expect(heard.text.isEmpty)
        #expect(!heard.wasCut)
        #expect(heard.lastFullyPlayed == nil)
    }
}

@Suite("SpeechKind carries why Canvas speaks and how urgently")
struct SpeechKindTests {

    @Test("urgency travels with announcements and task events; replies have none")
    func urgency() {
        #expect(SpeechKind.announcement(.waitForPause).urgency == .waitForPause)
        #expect(SpeechKind.taskEvent(.interrupt).urgency == .interrupt)
        #expect(SpeechKind.reply.urgency == nil)
        #expect(SpeechKind.aside.urgency == nil)
    }

    @Test("the player is told reply or announcement, as before")
    func playbackKind() {
        #expect(SpeechKind.reply.playback == .reply)
        #expect(SpeechKind.aside.playback == .reply)
        #expect(SpeechKind.taskEvent(.waitForPause).playback == .reply)
        #expect(SpeechKind.announcement(.waitForPause).playback == .announcement)
    }

    @Test("only an announcement closes the reply it opened")
    func closesReply() {
        #expect(SpeechKind.announcement(.waitForPause).closesReply)
        #expect(!SpeechKind.reply.closesReply)
        #expect(!SpeechKind.aside.closesReply)
        #expect(!SpeechKind.taskEvent(.waitForPause).closesReply)
    }
}

@Suite("QueueSpeaker: the one door to the speech queue")
struct QueueSpeakerTests {

    @Test("say returns once every part has played, with each part's outcome")
    func sayReturnsHeardWhenPlayed() async {
        let player = TaggedStreamingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let utterance = Utterance(parts: [
            SpeechChunk(text: "The build finished.", isMidSentence: false),
            SpeechChunk(text: "Three tests failed.", isMidSentence: false),
        ])
        let speaking = await speaker.start(utterance, as: .announcement(.waitForPause))
        let tags = await player.tags
        #expect(tags.map(\.text) == ["The build finished.", "Three tests failed."])
        for tag in tags { await player.report(UtterancePlayback(tag: tag, outcome: .complete)) }

        let heard = await speaking.heard()
        #expect(!heard.wasCut)
        #expect(heard.text == "The build finished. Three tests failed.")
        #expect(heard.lastFullyPlayed == 1)
    }

    @Test("an interrupt through the speaker settles an utterance still playing, as cut")
    func interruptSettlesOpenUtterance() async {
        let player = TaggedStreamingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speaking = await speaker.start(Utterance(parts: [
            SpeechChunk(text: "First.", isMidSentence: false),
            SpeechChunk(text: "Second.", isMidSentence: false),
        ]), as: .aside)
        let tags = await player.tags
        await player.report(UtterancePlayback(tag: tags[0], outcome: .complete))
        await speaker.interrupt()

        let heard = await speaking.heard()
        #expect(heard.wasCut)
        #expect(heard.lastFullyPlayedText == "First.")
        #expect(heard.chunks.map(\.playback) == [.complete, .notPlayed])
    }

    @Test("cancelling an owner settles only that owner's utterance")
    func cancelOwnerSettlesOnlyItsUtterance() async {
        // Per-utterance player: the unowned line is playing, the owned question waits behind it, and
        // cancelling the owner removes only it.
        let player = RecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let other = await speaker.start(Utterance("Unowned line."), as: .aside)
        let owned = await speaker.start(Utterance("Allow the edit?", owner: "q-1"), as: .aside)
        _ = await speaker.cancel(owner: "q-1")

        let heard = await owned.heard()
        #expect(heard.wasCut)
        #expect(heard.chunks.map(\.playback) == [.notPlayed])
        #expect(other.isSettled == false)
        await player.release()
        #expect(await other.heard().wasCut == false)
    }

    @Test("cancelling an owner leaves its utterance open while its audio still plays in a reply it does not end")
    func cancelOwnerThatCutNothingLeavesUtteranceOpen() async {
        // Streaming session: the question went in first, then the model kept talking, so the tail is not the
        // question's and the queue cuts nothing. The question's audio plays on; it must not be settled as not
        // played.
        let player = TaggedStreamingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let owned = await speaker.start(Utterance("Allow the edit?", owner: "q-1"), as: .aside)
        _ = await speaker.start(Utterance("The model keeps talking."), as: .aside)
        let cutWholeReply = await speaker.cancel(owner: "q-1")
        #expect(cutWholeReply == false)
        #expect(owned.isSettled == false)

        let tags = await player.tags
        await player.report(UtterancePlayback(tag: tags[0], outcome: .complete))
        #expect(await owned.heard().wasCut == false)
    }

    @Test("an utterance whose owner was cancelled before it reached the queue settles as not played")
    func rejectedPartsSettleAsNotPlayed() async {
        // The island-narration race: the owner is cancelled while the caller is suspended between claiming
        // its run and queueing the parts.
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let run = await speaker.beginOwnedRun(owner: "island-1")
        await speaker.cancel(owner: "island-1")
        let speaking = await speaker.start(Utterance(parts: [
            SpeechChunk(text: "Frame one.", isMidSentence: false),
            SpeechChunk(text: "Frame two.", isMidSentence: false),
        ], owner: "island-1"), as: .announcement(.waitForPause), ownerGeneration: run)

        #expect(speaking.isSettled, "a rejected utterance must not leave heard() waiting forever")
        if speaking.isSettled {
            #expect(await speaking.heard().chunks.map(\.playback) == [.notPlayed, .notPlayed])
        }
    }

    @Test("an aside on a player that never reports settles when the reply it joined plays out")
    func neverReportingPlayerSettlesAtSessionEnd() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speaking = await speaker.start(Utterance("Canvas aside."), as: .aside)
        // Whoever opened the reply closes it; this player never reports a text.
        await speaker.finishReply()
        await speaker.waitUntilIdle()

        #expect(speaking.isSettled)
        if speaking.isSettled {
            #expect(await speaking.heard().chunks.map(\.playback) == [.complete])
        }
    }

    @Test("a part that had started when it was cut, with no report yet, counts as cut")
    func startedUnreportedPartIsCut() async {
        // This player starts the session's audio as it opens, so part 0 has started; neither part has
        // reported when the interruption lands.
        let player = TaggedStreamingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speaking = await speaker.start(Utterance(parts: [
            SpeechChunk(text: "First.", isMidSentence: false),
            SpeechChunk(text: "Second.", isMidSentence: false),
        ]), as: .aside)
        await speaker.interrupt()

        let heard = await speaking.heard()
        #expect(heard.chunks.map(\.playback) == [.cut, .notPlayed])
        #expect(heard.lastFullyPlayed == nil)
    }

    @Test("an announcement closes its reply; an aside joins whatever is open")
    func announcementClosesItsReply() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        _ = await speaker.start(Utterance("Canvas aside."), as: .aside)
        #expect(await player.finished == 0)
        _ = await speaker.start(Utterance("Result is in."), as: .announcement(.waitForPause))
        #expect(await player.finished == 1)
    }

    @Test("a part's start is reported with its index")
    func partStartsAreReported() async {
        let player = RecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let box = IndexBox()
        _ = await speaker.start(Utterance(parts: [
            SpeechChunk(text: "Frame one.", isMidSentence: false),
        ]), as: .announcement(.interrupt), onPartStarted: { box.note($0) })
        await player.release()
        await speaker.waitUntilIdle()
        #expect(box.all == [0])
    }
}

final class IndexBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [Int] = []
    func note(_ index: Int) { lock.lock(); _all.append(index); lock.unlock() }
    var all: [Int] { lock.lock(); defer { lock.unlock() }; return _all }
}

// S4 (H3): a notice that waits for a pause does not start while a reply has the floor: from the end of the
// person's turn until its reply's one TTSStoppedFrame.
@Suite("QueueSpeaker: the floor")
struct FloorTests {
    @Test("F1: under a claimed floor a waitForPause announcement waits for the release; interrupt, aside and reply do not")
    func waitForPauseWaitsForTheFloor() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.claimFloor(turn: UUID())
        let announcement = Task { await speaker.start(Utterance("Result is in."), as: .announcement(.waitForPause)) }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(await player.enqueued.isEmpty, "the announcement waits")

        _ = await speaker.start(Utterance("Canvas aside."), as: .aside)
        _ = await speaker.start(Utterance("Model reply."), as: .reply)
        _ = await speaker.start(Utterance("Stop now."), as: .announcement(.interrupt))
        #expect(await player.enqueued.map(\.text) == ["Canvas aside.", "Model reply.", "Stop now."])

        speaker.releaseFloor()
        _ = await announcement.value
        #expect(await player.enqueued.map(\.text).last == "Result is in.")
        #expect(speaker.currentFloor == .free)
    }

    /// T5b: a consent question answered on the island while it waits for a pause is never said: cancelling
    /// its owner drops it.
    @Test("F4: cancelling an owner drops its line while it waits for the floor")
    func cancelDropsAWaitingOwnedLine() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.claimFloor(turn: UUID())
        let question = Task {
            await speaker.start(Utterance("Send the email to Priya?", owner: "consent-1"),
                                as: .announcement(.waitForPause))
        }
        let other = Task { await speaker.start(Utterance("Result is in."), as: .announcement(.waitForPause)) }
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 2 })

        _ = await speaker.cancel(owner: "consent-1")
        speaker.releaseFloor()
        let speaking = await question.value
        _ = await other.value

        #expect(await player.enqueued.map(\.text) == ["Result is in."], "only the unowned line is said")
        #expect(speaking.isSettled)
    }

    @Test("F2: the ceiling lets a waiting line speak anyway")
    func ceilingReleases() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player), floorCeiling: .milliseconds(60))
        speaker.claimFloor(turn: UUID())
        let started = ContinuousClock.now
        _ = await speaker.start(Utterance("Result is in."), as: .taskEvent(.waitForPause))
        #expect(ContinuousClock.now - started >= .milliseconds(50))
        #expect(await player.enqueued.map(\.text) == ["Result is in."])
    }

    @Test("F3: interrupt and releaseFloor both resume every waiter")
    func interruptAndReleaseResumeAll() async {
        let player = StreamingRecordingPlayer()
        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        speaker.claimFloor(turn: UUID())
        let first = Task { await speaker.start(Utterance("One."), as: .announcement(.waitForPause)) }
        let second = Task { await speaker.start(Utterance("Two."), as: .announcement(.waitForPause)) }
        // Both are waiting before the interrupt, whatever the load.
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 2 })
        #expect(await player.enqueued.isEmpty)
        await speaker.interrupt()
        _ = await first.value
        _ = await second.value
        #expect(Set(await player.enqueued.map(\.text)) == ["One.", "Two."])

        speaker.replyOpened(turn: nil)
        let third = Task { await speaker.start(Utterance("Three."), as: .announcement(.waitForPause)) }
        #expect(await waitUntil(2) { speaker.floorWaiterCount == 1 })
        #expect(!(await player.enqueued.map(\.text)).contains("Three."))
        speaker.releaseFloor()
        _ = await third.value
        #expect((await player.enqueued.map(\.text)).contains("Three."))
    }
}
