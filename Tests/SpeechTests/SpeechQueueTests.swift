import Foundation
import Testing
@testable import Base
@testable import Runtime
@testable import Stage
@testable import TestSupport

/// Records what it was asked to play, in order, and how long each took.
actor RecordingPlayer: UtterancePlaying {
    private(set) var playedChunks: [SpeechChunk] = []
    private(set) var cancelled = 0
    private var gate: CheckedContinuation<Void, Never>?

    /// Text only, for the tests that don't care about `isMidSentence`.
    var played: [String] { playedChunks.map(\.text) }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        playedChunks.append(chunk)
        onStart()
        // Blocks until `release` — this is what makes "did the second utterance cancel the first" observable at all.
        await withCheckedContinuation { self.gate = $0 }
    }
    // `async` rather than the brief's literal sync signature — see `UtterancePlaying.cancelCurrent`'s doc
    // comment in `VoiceTurn.swift`: an actor cannot satisfy a synchronous, non-isolated protocol requirement
    // while mutating its own isolated state (`cancelled`, `gate`) in the same call.
    func cancelCurrent() async { cancelled += 1; gate?.resume(); gate = nil }
    func release() { gate?.resume(); gate = nil }
}

/// Suspends one producer between deciding to speak and delivering its chunk. This makes the post-cancellation
/// enqueue race deterministic.
actor SuspensionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var waiting = false
    func wait() async {
        waiting = true
        await withCheckedContinuation { continuation = $0 }
        waiting = false
    }
    func open() { continuation?.resume(); continuation = nil }
}

/// Signals `onStart` only after a real delay, simulating a synthesizer that takes a moment to actually start
/// producing sound (`AVSpeechSynthesizer`'s `didStart` delegate callback, in production) — this is what
/// `firstAudioReflectsTheStartSignalDelay` below needs to prove `.firstAudio` is marked from that real
/// signal, not from `enqueue` merely returning.
actor DelayedStartPlayer: UtterancePlaying {
    private let delay: Duration
    init(delay: Duration) { self.delay = delay }
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        try? await Task.sleep(for: delay)
        onStart()
    }
    func cancelCurrent() async {}
}

actor StreamingRecordingPlayer: ReplyStreamingUtterancePlaying {
    private(set) var began = 0
    private(set) var enqueued: [SpeechChunk] = []
    private(set) var finished = 0
    private(set) var cancelled = 0

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        began += 1
        onStart()
        return true
    }

    func enqueueReply(_ chunk: SpeechChunk) async { enqueued.append(chunk) }
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        finished += 1
        onPlaybackFinished()
    }

    // The conventional path must stay unused when the session opens.
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        Issue.record("streaming player unexpectedly received play(_:)")
    }
    func cancelCurrent() async { cancelled += 1 }
}

/// Holds session creation across an actor suspension.
actor PausedOpeningStreamingPlayer: ReplyStreamingUtterancePlaying {
    private var openingContinuation: CheckedContinuation<Void, Never>?
    private(set) var isOpening = false
    private(set) var enqueued: [SpeechChunk] = []
    private(set) var cancelled = 0

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        isOpening = true
        await withCheckedContinuation { openingContinuation = $0 }
        isOpening = false
        return true
    }

    func enqueueReply(_ chunk: SpeechChunk) async { enqueued.append(chunk) }
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {}
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        Issue.record("a reply interrupted while opening must not fall through and speak")
    }
    func cancelCurrent() async { cancelled += 1 }

    func completeOpening() {
        openingContinuation?.resume()
        openingContinuation = nil
    }
}

/// Same session contract, but keeps the final audio tail outstanding until a test explicitly reports it played.
actor DrainingStreamingPlayer: ReplyStreamingUtterancePlaying {
    private var onFinished: (@Sendable () -> Void)?

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        onStart()
        return true
    }
    func enqueueReply(_ chunk: SpeechChunk) async {}
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        onFinished = onPlaybackFinished
    }
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        Issue.record("streaming player unexpectedly received play(_:)")
    }
    func cancelCurrent() async { onFinished = nil }
    func reportPlaybackFinished() { onFinished?(); onFinished = nil }
}

/// Give already-scheduled `Task`s a turn before asserting that something has NOT happened.
private func settleScheduledTasks() async {
    for _ in 0..<20 { await Task.yield() }
    try? await Task.sleep(for: .milliseconds(50))
    for _ in 0..<20 { await Task.yield() }
}

struct SpeechQueueTests {

    @Test("a reply-streaming player receives chunks immediately in one session")
    func streamingPlayerReceivesIncrementalReply() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "The first", isMidSentence: true))
        await queue.enqueue(SpeechChunk(text: " complete sentence.", isMidSentence: false))
        await queue.finishReply()

        #expect(await player.began == 1)
        #expect(await player.enqueued == [
            SpeechChunk(text: "The first", isMidSentence: true),
            SpeechChunk(text: "complete sentence.", isMidSentence: false),
        ])
        #expect(await player.finished == 1)
    }

    @Test("a streaming reply remains speaking until its audible tail drains")
    func streamingReplyWaitsForPlaybackDrain() async {
        let player = DrainingStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let finished = CompletionFlag()

        await queue.enqueue(SpeechChunk(text: "Still audible.", isMidSentence: false))
        await queue.finishReply { Task { await finished.signal() } }

        // `SpeechQueue.finishReply` hands the drain signal to a detached `Task`, so the "still speaking" half
        // of this test is only meaningful AFTER that task has had a turn — asserting immediately passes
        // whether or not the player honoured the drain, which is exactly how an earlier version of this test
        // survived having its player report playback finished the instant `finishReply` was called.
        await settleScheduledTasks()
        #expect(await queue.isSpeaking)
        #expect(await finished.isSet == false)

        await player.reportPlaybackFinished()

        #expect(await waitUntil(1) { await queue.isSpeaking == false })
        #expect(await waitUntil(1) { await finished.isSet })
    }

    @Test("waitUntilIdle waits for a reply-streaming PocketTTS tail")
    func waitUntilIdleWaitsForStreamingPlayback() async {
        let player = DrainingStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let returned = CompletionFlag()

        await queue.enqueue(SpeechChunk(text: "Still audible.", isMidSentence: false))
        await queue.finishReply()
        Task {
            await queue.waitUntilIdle()
            await returned.signal()
        }

        await settleScheduledTasks()
        #expect(await returned.isSet == false)

        await player.reportPlaybackFinished()
        #expect(await waitUntil(1) { await returned.isSet })
    }

    @Test("interrupt cancels an open reply-streaming session")
    func interruptCancelsStreamingReply() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)
        await queue.enqueue(SpeechChunk(text: "Speaking now.", isMidSentence: false))
        await queue.interrupt()
        #expect(await player.cancelled == 1)
        #expect(await queue.isSpeaking == false)
    }

    @Test("a reply interrupted while PocketTTS is opening cannot install a stale session")
    func interruptionDuringStreamingSessionOpeningLeavesNothingToSpeak() async {
        let player = PausedOpeningStreamingPlayer()
        let queue = SpeechQueue(player: player)

        let openingReply = Task {
            await queue.enqueue(SpeechChunk(text: "This reply must not survive the interruption.",
                                            isMidSentence: false))
        }
        #expect(await waitUntil(1) { await player.isOpening })

        // The queue is suspended in `beginReply`, so the interruption gets the actor before PocketTTS has
        // made its session live.
        await queue.interrupt()
        await player.completeOpening()
        await openingReply.value

        #expect(await player.enqueued.isEmpty)
        #expect(await player.cancelled == 2,
                "the first cancel sees no session; the second disposes of the late-opened one")
        #expect(await queue.isSpeaking == false)
    }

    @Test("an owner cancellation during streaming setup cannot install its late caption session")
    func ownerCancellationDuringStreamingOpeningRejectsLateSession() async {
        let player = PausedOpeningStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let owner = "loop-a"
        let token = await queue.beginOwnedRun(owner: owner)

        let openingCaption = Task {
            await queue.enqueue(SpeechChunk(text: "Late caption.", isMidSentence: false),
                                owner: owner, kind: .announcement, ownerGeneration: token)
        }
        #expect(await waitUntil(1) { await player.isOpening })

        await queue.cancel(owner: owner)
        await player.completeOpening()
        await openingCaption.value

        #expect(await player.enqueued.isEmpty)
        #expect(await player.cancelled == 1,
                "the session opened after cancellation must be disposed before it receives captions")
        #expect(await queue.isSpeaking == false)
    }

    @Test("a stale owned producer cannot close a newer reply session")
    func staleOwnedFinishIsIgnored() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)
        let owner = "loop-a"
        let oldToken = await queue.beginOwnedRun(owner: owner)
        await queue.enqueue(SpeechChunk(text: "Old caption.", isMidSentence: false),
                            owner: owner, kind: .announcement, ownerGeneration: oldToken)
        await queue.cancel(owner: owner)
        let newToken = await queue.beginOwnedRun(owner: owner)
        await queue.enqueue(SpeechChunk(text: "New caption.", isMidSentence: false),
                            owner: owner, kind: .announcement, ownerGeneration: newToken)

        let finished = CompletionFlag()
        await queue.finishReply(onPlaybackFinished: { Task { await finished.signal() } },
                                owner: owner, ownerGeneration: oldToken)

        #expect(await player.finished == 0)
        #expect(await finished.isSet == false)
        #expect(await queue.isSpeaking)
    }

    @Test("a second utterance queues behind the first instead of cancelling it")
    func secondUtteranceQueues() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "The tests are green.", isMidSentence: false))
        await queue.enqueue(SpeechChunk(text: "Two hundred and sixty one of them.", isMidSentence: false))

        // First is playing; second has not started and the first was NOT cancelled.
        try await Task.sleep(for: .milliseconds(20))
        #expect(await player.played == ["The tests are green."])
        #expect(await player.cancelled == 0)

        await player.release()
        try await Task.sleep(for: .milliseconds(20))
        #expect(await player.played == ["The tests are green.",
                                        "Two hundred and sixty one of them."])
        #expect(await player.cancelled == 0)
    }

    @Test("interrupt drops the queue and stops the current utterance")
    func interruptDropsEverything() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "One.", isMidSentence: false))
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false))
        await queue.enqueue(SpeechChunk(text: "Three.", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        await queue.interrupt()
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.cancelled == 1)
        // Two and Three must never be spoken.
        #expect(await player.played == ["One."])
        #expect(await queue.isSpeaking == false)
    }

    @Test("isMidSentence survives the queue and reaches the player unchanged")
    func isMidSentenceSurvivesTheQueue() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        // A fragment cut for length (mid-sentence) followed by a genuine sentence end — this is exactly the
        // shape `SpeechChunker` (Task B3) will produce, and the outermost consequence the reviewer's finding
        // named: nothing between `enqueue` and the player may drop or flip the flag, since a dropped `true`
        // is what makes PocketTTS capitalise, punctuate, and pad a fragment that was never a sentence.
        await queue.enqueue(SpeechChunk(text: "The fact store is capped", isMidSentence: true))
        try await Task.sleep(for: .milliseconds(20))   // let `play` actually start, so `gate` is set
        await player.release()
        try await Task.sleep(for: .milliseconds(20))

        await queue.enqueue(SpeechChunk(text: "at thirty thousand characters.", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))
        await player.release()
        try await Task.sleep(for: .milliseconds(20))

        let playedChunks = await player.playedChunks
        #expect(playedChunks == [
            SpeechChunk(text: "The fact store is capped", isMidSentence: true),
            SpeechChunk(text: "at thirty thousand characters.", isMidSentence: false),
        ])
    }

    // MARK: - Finding 1 (Task B5's fix wave): eou→audio measures real start

    /// Before this fix, the push-to-talk responder marked `.firstAudio` immediately after `await
    /// speech.enqueue(chunk)` returned — which is only when the chunk was APPENDED to `SpeechQueue`'s pending
    /// list, not when any sound left the speaker.
    @Test(".firstAudio is marked from the player's own start signal, not from enqueue returning")
    func firstAudioReflectsTheStartSignalDelay() async throws {
        let delay = Duration.milliseconds(150)
        let player = DelayedStartPlayer(delay: delay)
        let queue = SpeechQueue(player: player)
        let trace = TurnTrace(clock: { Date().timeIntervalSince1970 })
        trace.mark(.endOfUtterance)

        let before = ContinuousClock.now
        await queue.enqueue(SpeechChunk(text: "Hello there.", isMidSentence: false),
                             onStart: { trace.mark(.firstAudio) })
        let afterEnqueue = ContinuousClock.now

        // `enqueue` returns once the chunk is appended — long before the player's delayed start signal has
        // any chance to fire.
        #expect(afterEnqueue - before < .milliseconds(50),
                "enqueue must return almost immediately, well before the player's start delay")

        // The mark lands asynchronously, on SpeechQueue's own drain Task — poll for it rather than assuming a
        // fixed schedule.
        var sawMark = false
        for _ in 0..<50 {
            if !trace.summary.contains("eou→audio —") { sawMark = true; break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let observedAt = ContinuousClock.now
        #expect(sawMark, "the delayed start signal must eventually mark .firstAudio")
        #expect(observedAt - before >= delay - .milliseconds(30),
                "the mark must not appear before the player's own start delay has elapsed")
    }

    // MARK: - WaitUntilIdle

    /// `enqueue` returns as soon as the chunk is in the queue — the drain runs on its own `Task`.
    @Test("enqueue returns before the player has been asked to play anything")
    func enqueueDoesNotWaitForThePlayer() async throws {
        let player = CountingPlayer()
        let queue = SpeechQueue(player: player)
        await queue.enqueue(SpeechChunk(text: "one", isMidSentence: false))
        // Deliberately no `waitUntilIdle` — this documents the hazard the method exists to close, so nobody
        // removes it as redundant.
        #expect(await player.played.isEmpty)
        await queue.waitUntilIdle()
        #expect(await player.played == ["one"])
    }

    @Test("waitUntilIdle returns only once every queued chunk has played, in order")
    func waitUntilIdleDrainsEverything() async throws {
        let player = CountingPlayer()
        let queue = SpeechQueue(player: player)
        for text in ["one", "two", "three"] {
            await queue.enqueue(SpeechChunk(text: text, isMidSentence: false))
        }
        await queue.waitUntilIdle()
        #expect(await player.played == ["one", "two", "three"])
    }

    /// `interrupt` ends the current drain and a later `enqueue` starts a fresh one, so a single `await` on
    /// the handle observed at entry could return while a NEWER drain is still running.
    @Test("waitUntilIdle covers a drain that started after an interrupt")
    func waitUntilIdleCoversARestartedDrain() async throws {
        let player = CountingPlayer()
        let queue = SpeechQueue(player: player)
        await queue.enqueue(SpeechChunk(text: "dropped", isMidSentence: false))
        await queue.interrupt()
        await queue.enqueue(SpeechChunk(text: "kept", isMidSentence: false))
        await queue.waitUntilIdle()
        #expect(await player.played.contains("kept"))
    }

    @Test("waitUntilIdle on a queue that never spoke returns immediately")
    func waitUntilIdleOnAnEmptyQueueIsANoOp() async throws {
        let queue = SpeechQueue(player: CountingPlayer())
        await queue.waitUntilIdle()
    }

    /// Guards the one real defect the instrumentation itself shipped with, found by reading its own first output.
    @Test("the trace clock's first reading is not a wrapped negative")
    func traceClockDoesNotWrapOnItsFirstReading() async throws {
        let first = SpeechTrace.now()
        #expect(first >= 0)
        // One hour, i.e. "obviously not 2^64 nanoseconds".
        #expect(first < 3_600_000)
        #expect(SpeechTrace.since(first) >= 0)
    }

    /// Records only what it was asked to play, and never blocks — the blocking players elsewhere in the suite
    /// exist to observe a chunk mid-flight, which is the opposite of what these tests need.
    actor CountingPlayer: UtterancePlaying {
        private(set) var played: [String] = []
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            played.append(chunk.text)
            onStart()
        }
        func cancelCurrent() async {}
    }
}

/// A beat before anything Canvas says on its OWN initiative.
@Suite("A beat before an announcement")
struct SpokenBeatTests {

    @Test("one beat goes in front, and the words are untouched")
    func prependsExactlyOneBeat() {
        let words = SpeechChunk(text: "Three came back.", isMidSentence: false)

        let out = SpeechChunk.withLeadingBeat([words])

        #expect(out.count == 2)
        #expect(out.first == SpeechChunk.beat)
        #expect(out.dropFirst() == [words])
    }

    /// Every announcement path funnels through one helper, and one of them (a lookup answered into a live
    /// conversation) is reachable twice in a row.
    @Test("a run already beginning with a beat does not get a second")
    func neverTwoBeats() {
        let already = SpeechChunk.withLeadingBeat([SpeechChunk(text: "Done.", isMidSentence: false)])

        #expect(SpeechChunk.withLeadingBeat(already) == already)
    }

    /// Nothing to announce is not a pause — it is silence that should cost nothing.
    @Test("nothing in, nothing out")
    func notOnEmpty() {
        #expect(SpeechChunk.withLeadingBeat([]).isEmpty)
    }

    /// The beat is a full sentence, deliberately.
    @Test("the beat carries no words")
    func theBeatIsPunctuationOnly() {
        #expect(SpeechChunk.beat.text.allSatisfy { ".!?…—".contains($0) })
        #expect(SpeechChunk.beat.isMidSentence == false)
    }
}

/// The hard half is the second word: cut *that question's* speech.
@Suite("Cancelling one owner's speech")
struct SpeechQueueOwnershipTests {

    @Test("a suspended owned producer cannot enqueue captions after its owner is cancelled")
    func cancelledOwnerRejectsLateProducerChunk() async {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let gate = SuspensionGate()
        let generation = await queue.beginOwnedRun(owner: "loop-a")
        let producer = Task {
            await gate.wait()
            await queue.enqueue(SpeechChunk(text: "Late caption.", isMidSentence: false),
                                owner: "loop-a", kind: .announcement,
                                ownerGeneration: generation)
        }
        while !(await gate.waiting) { await Task.yield() }

        await queue.cancel(owner: "loop-a")
        await gate.open()
        await producer.value
        await queue.waitUntilIdle()

        #expect(await player.played.isEmpty,
                "a producer resumed after cancellation must not repopulate the owner's queue")
    }

    @Test("cancel(owner:) removes the owner's queued chunks and leaves the rest of the queue")
    func cancelRemovesQueuedOwnedChunks() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "The model is mid-sentence.", isMidSentence: false))
        await queue.enqueue(SpeechChunk(text: "May I write app.py?", isMidSentence: false),
                            owner: "req-1")
        await queue.enqueue(SpeechChunk(text: "And the rest of the reply.", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        await queue.cancel(owner: "req-1")

        // Nothing playing was the owner's, so nothing was interrupted.
        #expect(await player.cancelled == 0)
        #expect(await player.played == ["The model is mid-sentence."])

        await player.release()
        try await Task.sleep(for: .milliseconds(20))
        // The question is gone from the queue; what was behind it still runs.
        #expect(await player.played == ["The model is mid-sentence.",
                                        "And the rest of the reply."])
    }

    @Test("cancel(owner:) interrupts the owned chunk that is playing right now")
    func cancelInterruptsThePlayingOwnedChunk() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "May I write app.py?", isMidSentence: false),
                            owner: "req-1")
        try await Task.sleep(for: .milliseconds(20))
        // "app.py" reaches the synthesiser as "app dot py": the queue filters every utterance through `SpokenText`.
        #expect(await player.played == ["May I write app dot py?"])

        await queue.cancel(owner: "req-1")
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.cancelled == 1, "the answered question kept talking")
    }

    /// The half that is easy to get wrong and impossible to notice from a test that only checks the cut
    /// happened: a reply the person is still listening to must survive an Allow click entirely.
    @Test("cancel(owner:) never interrupts speech that is not the owner's")
    func cancelLeavesUnownedPlaybackAlone() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "Here is what I found in the runner.",
                                        isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        await queue.cancel(owner: "req-1")
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.cancelled == 0, "answering a question silenced the model's own reply")
        #expect(await queue.isSpeaking)
    }

    /// A reply-streaming session (PocketTTS) is one unit: its frames are generated ahead of the speaker and
    /// there is no per-chunk handle to cancel.
    @Test("a streaming session whose tail is the owner's is cancelled whole")
    func cancelInterruptsOwnedStreamingTail() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "I've read the file.", isMidSentence: false))
        await queue.enqueue(SpeechChunk(text: "May I write app.py?", isMidSentence: false),
                            owner: "req-1")

        await queue.cancel(owner: "req-1")

        #expect(await player.cancelled == 1)
        #expect(await queue.isSpeaking == false)
    }

    @Test("a streaming session that has gone on to say something else is left alone")
    func cancelLeavesStreamingSessionThatMovedOn() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "May I write app.py?", isMidSentence: false),
                            owner: "req-1")
        await queue.enqueue(SpeechChunk(text: "Meanwhile, the tests are green.",
                                        isMidSentence: false))

        await queue.cancel(owner: "req-1")

        #expect(await player.cancelled == 0)
    }

    @Test("cancel(owner:) for an owner with nothing of its own is a no-op")
    func cancelForAnUnknownOwnerDoesNothing() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "One.", isMidSentence: false), owner: "req-1")
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false), owner: "req-1")
        try await Task.sleep(for: .milliseconds(20))

        await queue.cancel(owner: "req-2")
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.cancelled == 0)
        #expect(await player.played == ["One."])
    }
}

// MARK: - Everything audible is ear-friendly

/// The queue is the one place every utterance in the app passes through, which is exactly why the
/// ear-friendly filter is applied HERE rather than at the nine places that build a spoken string.
@Suite("SpeechQueue filters what it plays")
struct SpeechQueueSpokenTextTests {

    @Test("a path handed to the queue reaches the player as a filename")
    func pathsAreFilteredBeforeTheyArePlayed() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(
            text: "I wrote /Users/me/repo/Sources/App/MainScreen.swift", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.played == ["I wrote Main Screen dot swift"])
    }

    @Test("markdown from the model never reaches the synthesiser")
    func markdownIsFilteredBeforeItIsPlayed() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "**Fixed** the `retry`.", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.played == ["Fixed the retry."])
    }

    /// A mid-sentence chunk is a FRAGMENT of a sentence the queue cannot see the end of.
    @Test("a mid-sentence chunk is filtered but never clipped")
    func midSentenceChunksAreNotClipped() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        let long = String(repeating: "and then it kept going ", count: 30)
        #expect(long.count > SpokenText.speechCharacterLimit, "the fixture must exceed the cap")
        await queue.enqueue(SpeechChunk(text: long, isMidSentence: true))
        try await Task.sleep(for: .milliseconds(20))

        let played = await player.played
        #expect(played.count == 1)
        #expect((played.first?.count ?? 0) > SpokenText.speechCharacterLimit,
                "a fragment must not be cut at a boundary it does not contain")
    }

    /// `SpeechChunk.beat` is a bare "." that PocketTTS pads into ~400ms of silence.
    @Test("the beat survives the queue's filter")
    func beatSurvivesTheQueue() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk.beat)
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.played == ["."])
    }
}

/// Records which KIND each utterance was played as.
actor KindRecordingPlayer: UtterancePlaying {
    private(set) var kinds: [PlaybackKind] = []

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        await play(chunk, kind: .reply, onStart: onStart)
    }

    func play(_ chunk: SpeechChunk, kind: PlaybackKind,
              onStart: @escaping @Sendable () -> Void) async {
        kinds.append(kind)
        onStart()
    }

    func cancelCurrent() async {}
}

/// Same, for the reply-streaming path, where the kind is decided once per session rather than once per chunk.
actor KindRecordingStreamingPlayer: ReplyStreamingUtterancePlaying {
    private(set) var sessionKinds: [PlaybackKind] = []

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        await beginReply(kind: .reply, onStart: onStart)
    }

    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool {
        sessionKinds.append(kind)
        onStart()
        return true
    }

    func enqueueReply(_ chunk: SpeechChunk) async {}
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        onPlaybackFinished()
    }
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {}
    func cancelCurrent() async {}
}

/// The queue is where an announcement stops being indistinguishable from a reply. These two go through the
/// existential on purpose.
@Suite("SpeechQueue tells the player why it is speaking")
struct SpeechQueueKindTests {

    @Test("the kind reaches a per-utterance player through the existential")
    func kindReachesThePerUtterancePlayer() async throws {
        let player = KindRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "Your work finished.", isMidSentence: false),
                            owner: nil, kind: .announcement)
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.kinds == [.announcement])
    }

    @Test("the kind reaches a streaming player when the session opens")
    func kindReachesTheStreamingSession() async throws {
        let player = KindRecordingStreamingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "Your work finished.", isMidSentence: false),
                            owner: nil, kind: .announcement)
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.sessionKinds == [.announcement])
    }

    @Test("an ordinary reply is still a reply")
    func repliesStayReplies() async throws {
        let player = KindRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(SpeechChunk(text: "Here is the answer.", isMidSentence: false))
        try await Task.sleep(for: .milliseconds(20))

        #expect(await player.kinds == [.reply])
    }
}

// MARK: -: utterance ids end to end

/// A session player that takes the queue's tag and lets a test report what became of each utterance, the way
/// `PocketTtsUtterancePlayer` does from the device's played-back callbacks.
actor TaggedStreamingPlayer: ReplyStreamingUtterancePlaying {
    private(set) var tags: [UtteranceTag] = []
    private(set) var cancelled = 0
    private var reports: [Int: @Sendable (UtterancePlayback) -> Void] = [:]

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        onStart()
        return true
    }
    func enqueueReply(_ chunk: SpeechChunk) async {
        Issue.record("the untagged enqueueReply was reached — the utterance id was dropped")
    }
    func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                      onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
        tags.append(tag)
        reports[tag.id] = onPlayed
    }
    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {}
    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        Issue.record("streaming player unexpectedly received play(_:)")
    }
    func cancelCurrent() async { cancelled += 1 }

    /// What the device would say: this utterance's audio ended like so.
    func report(_ playback: UtterancePlayback) {
        reports.removeValue(forKey: playback.id)?(playback)
    }
}

/// Collects `onPlayed` reports from whatever isolation the queue fires them on.
final class PlaybackBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _all: [UtterancePlayback] = []
    func note(_ playback: UtterancePlayback) { lock.lock(); _all.append(playback); lock.unlock() }
    var all: [UtterancePlayback] { lock.lock(); defer { lock.unlock() }; return _all }
}

/// The queue mints `#4` and logs it in `ENQUEUED` and `HANDED`, then hands the player a bare string.
@Suite("SpeechQueue carries the utterance id to the player and back")
struct SpeechQueueUtteranceIdTests {

    private static func chunk(_ text: String) -> SpeechChunk {
        SpeechChunk(text: text, isMidSentence: false)
    }

    @Test("a streaming player receives the id, owner and text, and its report comes back to the enqueuer")
    func theStreamingPlayerGetsTheTagAndReportsAgainstIt() async throws {
        let player = TaggedStreamingPlayer()
        let queue = SpeechQueue(player: player)
        let box = PlaybackBox()

        await queue.enqueue(Self.chunk("I can look up the current status of PR 22."),
                            owner: nil, onPlayed: { box.note($0) })
        await queue.enqueue(Self.chunk("Shall I go ahead? Say yes go ahead, or no stop."),
                            owner: "gate-1", onPlayed: { box.note($0) })

        let tags = await player.tags
        #expect(tags.map(\.id) == [1, 2], "the queue's own ids, as ENQUEUED prints them")
        #expect(tags.map(\.owner) == [nil, "gate-1"])
        #expect(tags.last?.text.hasPrefix("Shall I go ahead?") == true)
        #expect(box.all.isEmpty, "nothing has played")

        let question = try #require(tags.last)
        await player.report(UtterancePlayback(tag: question, outcome: .complete,
                                              framesGenerated: 40, framesPlayed: 40,
                                              chunksStarted: 1, chunkCount: 1))
        _ = await waitUntil(2) { box.all.count == 1 }
        let report = try #require(box.all.first)
        #expect(report.id == 2)
        #expect(report.owner == "gate-1")
        #expect(report.isComplete)
        #expect(report.framesPlayed == 40)
    }

    @Test("the per-utterance path reports complete when play returns, and cut when its owner cancels it")
    func thePerUtterancePathReportsToo() async throws {
        let player = RecordingPlayer()
        let queue = SpeechQueue(player: player)
        let box = PlaybackBox()

        await queue.enqueue(Self.chunk("One."), owner: nil, onPlayed: { box.note($0) })
        _ = await waitUntil(2) { await player.played == ["One."] }
        #expect(box.all.isEmpty, "still playing")
        await player.release()
        _ = await waitUntil(2) { box.all.count == 1 }
        let first = try #require(box.all.first)
        #expect(first.id == 1)
        #expect(first.outcome == .complete)
        #expect(first.text == "One.")

        await queue.enqueue(Self.chunk("Shall I go ahead?"), owner: "gate-1", onPlayed: { box.note($0) })
        _ = await waitUntil(2) { await player.played.count == 2 }
        await queue.cancel(owner: "gate-1")
        _ = await waitUntil(2) { box.all.count == 2 }
        let second = try #require(box.all.last)
        #expect(second.id == 2)
        #expect(second.owner == "gate-1")
        #expect(second.outcome == .cut)
    }

    @Test("cancel(owner:) says whether it cut the whole streaming reply")
    func cancelReportsWhetherTheReplyWasCut() async {
        let player = StreamingRecordingPlayer()
        let queue = SpeechQueue(player: player)

        await queue.enqueue(Self.chunk("Here is what I found."), owner: nil)
        await queue.enqueue(Self.chunk("Shall I go ahead?"), owner: "gate-1")

        #expect(await queue.cancel(owner: "someone-else") == false,
                "not the tail owner: the session is left alone")
        #expect(await player.cancelled == 0)
        #expect(await queue.cancel(owner: "gate-1") == true,
                "the tail owner's cancel ends the session, and nothing else will report that end")
        #expect(await player.cancelled == 1)
    }
}
