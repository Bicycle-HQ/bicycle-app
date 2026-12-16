import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// The deferred ceiling measures audio played, not reports; a queued reply's close stops the reply before it
// when that one's close was lost; a held reply does not stop while its gist is audible on an empty next
// reply; a `.replace` over an owned reply stops it first; an `.append` that opens the model's reply leaves it
// open; the Stop button cuts a reply only while one is speaking; a close with no reply is not taken for a
// reply that opened after it.
struct HeldNudgeFixRound4Tests {

    typealias Rig = HeldNudgeFixRoundTests.Rig
    typealias FixPlayer = HeldNudgeFixRoundTests.FixPlayer

    static func text(_ text: String, owner: String? = nil) -> TTSTextFrame {
        HeldNudgeFixRoundTests.text(text, owner: owner)
    }

    static func startsAndStops(_ rig: Rig) async -> [String] {
        await HeldNudgeFixRound2Tests.startsAndStops(rig)
    }

    /// A `sleep` that returns one call at a time, when the test steps it.
    final class StepSleep: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var count = 0
        func sleep(_ duration: Duration) async {
            await withCheckedContinuation { continuation in
                lock.lock(); count += 1; waiting.append(continuation); lock.unlock()
            }
        }
        var asked: Int { lock.lock(); defer { lock.unlock() }; return count }
        var pending: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }
        func step() {
            lock.lock()
            let next = waiting.isEmpty ? nil : waiting.removeFirst()
            lock.unlock()
            next?.resume()
        }
    }

    /// Bicycle's shape: it counts played audio as it goes, reports every text only when the reply completes,
    /// and here never drains or finishes.
    final class ProgressPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var log: [String] = []
        private var reports: [(UtteranceTag, @Sendable (UtterancePlayback) -> Void)] = []
        private var cancelCount = 0
        private var played = 0.0
        private var open = false

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            lock.withLock { open = true; played = 0 }
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {
            lock.withLock { log.append(chunk.text) }
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            lock.withLock { log.append(chunk.text); reports.append((tag, onPlayed)) }
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {}
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            Issue.record("streaming player unexpectedly received play(_:)")
        }
        func cancelCurrent() async {
            let due = lock.withLock {
                cancelCount += 1
                open = false
                defer { reports.removeAll() }
                return reports
            }
            for (tag, report) in due { report(UtterancePlayback(tag: tag, outcome: .cut)) }
        }
        var playedReplySeconds: Double? { lock.lock(); defer { lock.unlock() }; return open ? played : nil }
        func advance(_ seconds: Double) { lock.lock(); played += seconds; lock.unlock() }
        var said: [String] { lock.lock(); defer { lock.unlock() }; return log }
        var cancels: Int { lock.lock(); defer { lock.unlock() }; return cancelCount }
    }

    final class Ends: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SpeechQueue.ChunkEnd] = []
        func add(_ end: SpeechQueue.ChunkEnd) { lock.lock(); items.append(end); lock.unlock() }
        var all: [SpeechQueue.ChunkEnd] { lock.lock(); defer { lock.unlock() }; return items }
    }

    // MARK: - Item 1: the deferred ceiling measures audio, not reports

    @Test("1a: a closed session still playing audio, with no report in the window, is not cut by the ceiling")
    func ceilingWaitsForPlayingAudio() async {
        let player = ProgressPlayer()
        let sleeps = StepSleep()
        let queue = SpeechQueue(player: player, deferredCeiling: .seconds(10), sleep: { await sleeps.sleep($0) })
        await queue.enqueue(SpeechChunk(text: "A long healthy answer.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: {})
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false), owner: nil)
        #expect(await waitUntil(2) { sleeps.pending == 1 })
        // Bicycle played four seconds of it and reported nothing yet.
        player.advance(4)
        sleeps.step()
        #expect(await waitUntil(2) { sleeps.asked == 2 && sleeps.pending == 1 }, "the ceiling re-arms")
        #expect(player.cancels == 0, "a reply still playing is never cut by the ceiling")
        #expect(player.said == ["A long healthy answer."], "\(player.said)")
    }

    @Test("1b: a ceiling cut settles the closed session's texts as cut, not played out")
    func ceilingCutIsNotPlayedOut() async {
        let player = ProgressPlayer()
        let sleeps = StepSleep()
        let ends = Ends()
        let queue = SpeechQueue(player: player, deferredCeiling: .seconds(10), sleep: { await sleeps.sleep($0) })
        await queue.enqueue(SpeechChunk(text: "Stuck.", isMidSentence: false), owner: nil,
                            onEnded: { ends.add($0) })
        await queue.finishReply(onPlaybackFinished: {})
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false), owner: nil)
        #expect(await waitUntil(2) { sleeps.pending == 1 })
        sleeps.step()   // no audio played for the whole window
        #expect(await waitUntil(2) { player.said.contains("Two.") }, "\(player.said)")
        #expect(player.cancels == 1)
        #expect(ends.all == [.sessionCut], "\(ends.all)")
    }

    // MARK: - Item 2: a lost close while other audio keeps the queue playing

    @Test("2: a queued reply's close stops the reply before it whose close was lost, then itself")
    func queuedCloseStopsLostReply() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Answer one."))
        await rig.send(Self.text("Answer one."))
        await rig.end()
        // `cancelAnnouncements` → the queue alone: reply one's close is dropped.
        await rig.queue.interrupt()
        // Unrelated audio keeps the queue playing.
        await rig.queue.enqueue(SpeechChunk(text: "A notice.", isMidSentence: false), owner: "notice")

        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Next answer."))
        await rig.send(Self.text("Next answer."))
        await rig.end()
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig).count == 4 })
        try? await Task.sleep(for: .milliseconds(50))
        let order = await Self.startsAndStops(rig)
        #expect(order == ["start", "stop", "start", "stop"], "\(order)")
        #expect(rig.speaker.currentFloor == .free, "\(rig.speaker.currentFloor)")
    }

    // MARK: - Item 3: an empty next reply while the gist plays

    // MARK: - Item 4: `.replace` over an owned reply

    @Test("4: a .replace line over an owned reply stops that reply before it starts")
    func replaceStopsOwnedReply() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.send(Self.text("Shall I go ahead?", owner: "permission"))
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.",
                                                         announces: .replace)))
        let opened = await Self.startsAndStops(rig)
        #expect(opened == ["start", "stop", "start"], "\(opened)")
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig).count == 4 })
        try? await Task.sleep(for: .milliseconds(50))
        let order = await Self.startsAndStops(rig)
        #expect(order == ["start", "stop", "start", "stop"], "\(order)")
        #expect(rig.speaker.currentFloor == .free, "\(rig.speaker.currentFloor)")
    }

    // MARK: - Item 5: `.append` that opens the model's reply

    @Test("5: a dispatch line that opens the reply while the model writes it does not close it")
    func appendOpeningLineLeavesReplyOpen() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.model(LLMResponseStartFrame())
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .append)))
        #expect(rig.player.closes == 0, "the model is still writing this reply")
        await rig.model(LLMTextFrame(delta: "Answer."))
        await rig.send(Self.text("Answer."))
        await rig.end()
        #expect(rig.player.closes == 1)
        #expect(rig.player.said == ["Sending an agent.", "Answer."], "\(rig.player.said)")
        #expect(rig.player.rejected.isEmpty, "\(rig.player.rejected)")
        rig.player.playOut()
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        let order = await Self.startsAndStops(rig)
        #expect(order == ["start", "stop"], "\(order)")
    }

    // MARK: - Item 6: Stop cuts a reply only while one is speaking

    @Test("6: the Stop button cuts the reply only while Canvas is speaking")
    func stopCutsOnlyASpeakingReply() {
        var presentation = ConversationPresentation()
        presentation.beginStarting()
        presentation.markLive()
        presentation.apply(.thinking)
        #expect(!presentation.stopCutsReply, "a turn the model is thinking about is not cancelled")
        presentation.apply(.speaking)
        #expect(presentation.stopCutsReply)
    }

    // MARK: - Item 7: a close with no reply, after a reply opened and stopped

    /// Plays its first text per utterance, held until the test releases it, and streams every reply after
    /// that; a session finishes when told.
    final class MixedPlayer: ReplyStreamingUtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var refuses = true
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var finishers: [@Sendable () -> Void] = []

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            let opens = lock.withLock { () -> Bool in
                defer { refuses = false }
                return !refuses
            }
            if opens { onStart() }
            return opens
        }
        func enqueueReply(_ chunk: SpeechChunk) async {}
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
            lock.withLock { finishers.append(onPlaybackFinished) }
        }
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            onStart()
            await withCheckedContinuation { continuation in
                lock.lock(); waiting.append(continuation); lock.unlock()
            }
        }
        func cancelCurrent() async {
            let held = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                defer { waiting.removeAll() }
                return waiting
            }
            for continuation in held { continuation.resume() }
        }
        var playing: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }
        var closing: Int { lock.lock(); defer { lock.unlock() }; return finishers.count }
        func release() {
            lock.lock()
            let next = waiting.isEmpty ? nil : waiting.removeFirst()
            lock.unlock()
            next?.resume()
        }
        func finish() {
            lock.lock()
            let due = finishers
            finishers.removeAll()
            lock.unlock()
            for callback in due { callback() }
        }
    }

    @Test("7: a close with no reply that comes back after a later reply stopped pushes no second stop")
    func emptyCloseAfterLaterReplyIsSkipped() async {
        let player = MixedPlayer()
        let queue = SpeechQueue(player: player)
        let recorder = HeldNudgeTests.Recorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }
        let sink = SpeakerSink(queue: queue, cueCharactersPerSecond: nil, history: nil)
        func stops() async -> Int { await recorder.stoppedUp.count }

        // Something unrelated plays per utterance, so the close below waits.
        await queue.enqueue(SpeechChunk(text: "A notice.", isMidSentence: false), owner: "notice")
        #expect(await waitUntil(2) { player.playing == 1 })
        // A reply end with no text: its close waits for the queue to idle.
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        _ = await sink.process(Self.text("Answer."), push: push)
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        player.release()
        #expect(await waitUntil(2) { player.playing == 0 && player.closing == 1 })
        player.finish()
        #expect(await waitUntil(2) { await stops() == 1 })
        // The queue idles; the empty end's close comes back now.
        try? await Task.sleep(for: .milliseconds(100))
        #expect(await stops() == 1, "the empty end's close is not the stopped reply's")
    }
}
