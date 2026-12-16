import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// Every reply gets exactly one start and one stop, even after a lost close or a queue-only interrupt; a
// closed session that never drains does not hold text forever; a line that joins the model's reply does not
// close it; a held reply does not stop while its gist is still audible; a queued reply keeps its cues.
struct HeldNudgeFixRound3Tests {

    typealias Rig = HeldNudgeFixRoundTests.Rig
    typealias FixPlayer = HeldNudgeFixRoundTests.FixPlayer

    static func text(_ text: String, owner: String? = nil) -> TTSTextFrame {
        HeldNudgeFixRoundTests.text(text, owner: owner)
    }

    static func startsAndStops(_ rig: Rig) async -> [String] {
        await HeldNudgeFixRound2Tests.startsAndStops(rig)
    }

    /// Holds the first upstream `TTSStoppedFrame` inside the push until the test releases it, so a frame can
    /// be processed while the sink is suspended in the middle of a reply's stop.
    final class StopGate: @unchecked Sendable {
        private let lock = NSLock()
        private var armed = true
        private var held: CheckedContinuation<Void, Never>?
        private var released = false

        func pass(_ frame: any Frame, _ direction: Direction) async {
            guard frame is TTSStoppedFrame, direction == .upstream else { return }
            await withCheckedContinuation { continuation in
                lock.lock()
                guard armed, !released else { lock.unlock(); continuation.resume(); return }
                armed = false
                held = continuation
                lock.unlock()
            }
        }
        var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return held != nil }
        func release() {
            lock.lock()
            released = true
            let continuation = held
            held = nil
            lock.unlock()
            continuation?.resume()
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func bump() { lock.lock(); count += 1; lock.unlock() }
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    }

    // MARK: - Item 1: a chunk during the stop of the reply before it

    @Test("1: a queued reply's chunk processed while the reply before it is stopping stays in that reply")
    func chunkDuringStopStaysInQueuedReply() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        let gate = StopGate()
        let inner = rig.push
        let push = Push { frame, direction in
            await gate.pass(frame, direction)
            await inner(frame, direction)
        }
        func send(_ frame: any Frame) async { _ = await rig.sink.process(frame, push: push) }
        func model(_ frame: any Frame) async {
            _ = await rig.assistant.process(frame, push: Push { _, _ in })
            if !(frame is LLMTextFrame) { await send(frame) }
        }

        await model(LLMResponseStartFrame())
        await model(LLMTextFrame(delta: "Answer one."))
        await send(Self.text("Answer one."))
        await model(LLMResponseEndFrame(stopReason: nil))
        // The next reply begins while the first still plays: it queues.
        await model(LLMResponseStartFrame())
        await model(LLMTextFrame(delta: "Second one. Second two."))
        await send(Self.text("Second one."))

        rig.player.playOut()
        // The first reply's stop is pushed and held there.
        #expect(await waitUntil(2) { gate.isHolding }, "the first reply's stop was never pushed")
        await send(Self.text("Second two."))
        gate.release()

        await model(LLMResponseEndFrame(stopReason: nil))
        #expect(await waitUntil(2) { rig.player.said.contains("Second two.") }, "\(rig.player.said)")
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig).count >= 4 })
        try? await Task.sleep(for: .milliseconds(50))
        let order = await Self.startsAndStops(rig)
        #expect(order == ["start", "stop", "start", "stop"], "\(order)")
        #expect(rig.player.rejected.isEmpty, "\(rig.player.rejected)")
        #expect(rig.speaker.currentFloor == .free, "\(rig.speaker.currentFloor)")

        // The sink is not wedged: a third reply has its own start and stop.
        await model(LLMResponseStartFrame())
        await send(Self.text("Third."))
        await model(LLMResponseEndFrame(stopReason: nil))
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig).count == 6 })
        let after = await Self.startsAndStops(rig)
        #expect(after == ["start", "stop", "start", "stop", "start", "stop"], "\(after)")
    }

    // MARK: - Item 2: a queue interrupt the sink never hears about

    @Test("2: after a queue-only interrupt the next reply is not queued behind one that will never stop")
    func queueOnlyInterruptDoesNotWedge() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Answer one."))
        await rig.send(Self.text("Answer one."))
        await rig.end()
        // The Stop button's old path: the queue alone, its closers dropped.
        await rig.queue.interrupt()

        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Next answer."))
        await rig.send(Self.text("Next answer."))
        #expect(await waitUntil(2) { await Self.startsAndStops(rig) == ["start", "stop", "start"] })
        let opened = await Self.startsAndStops(rig)
        #expect(opened == ["start", "stop", "start"], "\(opened)")
        #expect(await waitUntil(2) { rig.player.said.contains("Next answer.") }, "\(rig.player.said)")
        await rig.end()
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig).count == 4 })
        let closed = await Self.startsAndStops(rig)
        #expect(closed == ["start", "stop", "start", "stop"], "\(closed)")
        #expect(rig.speaker.currentFloor == .free, "\(rig.speaker.currentFloor)")
    }

    // MARK: - Item 3: a closed session that never drains

    @Test("3: text deferred behind a closed session that never drains goes on at the ceiling")
    func deferredTextHasACeiling() async {
        let player = FixPlayer(rejectsAfterClose: true)
        let queue = SpeechQueue(player: player, deferredCeiling: .milliseconds(50))
        let finished = Flag()
        await queue.enqueue(SpeechChunk(text: "One.", isMidSentence: false), owner: nil)
        await queue.finishReply(onPlaybackFinished: { finished.bump() })
        await queue.enqueue(SpeechChunk(text: "Two.", isMidSentence: false), owner: nil)
        #expect(player.said == ["One."], "the closed session takes no more text")
        // The closed session never reports, drains or finishes.
        #expect(await waitUntil(2) { player.said.contains("Two.") }, "\(player.said)")
        #expect(finished.value == 1, "the old session is taken as played out")
        #expect(player.rejected.isEmpty, "\(player.rejected)")
        #expect(player.sessions == 2)
    }

    // MARK: - Item 4: a line joining the model's reply mid-stream

    @Test("4: a dispatch line that joins the model's reply mid-stream does not close it")
    func joinedLineLeavesReplyOpen() async {
        let rig = Rig(FixPlayer(rejectsAfterClose: true))
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "First part. Second part."))
        await rig.send(Self.text("First part."))
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .append)))
        #expect(rig.player.closes == 0, "the model is still writing this reply")
        await rig.send(Self.text("Second part."))
        await rig.end()
        #expect(rig.player.closes == 1)
        #expect(rig.player.said == ["First part.", "Sending an agent.", "Second part."], "\(rig.player.said)")
        #expect(rig.player.rejected.isEmpty, "\(rig.player.rejected)")
        rig.player.playOut()
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        let order = await Self.startsAndStops(rig)
        #expect(order == ["start", "stop"], "\(order)")
    }

    // MARK: - Item 5: the next reply begins while the gist still plays

    // MARK: - Item 7: a reply's stop keeps the queued reply's cues

    /// A per-utterance (system voice) player: each `play` starts at once and returns only when the test releases it.
    final class GatedVoice: UtterancePlaying, @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            onStart()
            await withCheckedContinuation { continuation in
                lock.lock(); waiting.append(continuation); lock.unlock()
            }
        }
        func play(_ chunk: SpeechChunk, kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async {
            await play(chunk, onStart: onStart)
        }
        func cancelCurrent() async { while release() {} }
        var playing: Int { lock.lock(); defer { lock.unlock() }; return waiting.count }
        @discardableResult
        func release() -> Bool {
            lock.lock()
            guard !waiting.isEmpty else { lock.unlock(); return false }
            let next = waiting.removeFirst()
            lock.unlock()
            next.resume()
            return true
        }
    }

    @Test("7: the stop of the reply before it does not cancel a queued reply's waiting cue (system voice)")
    func queuedReplyKeepsItsCue() async {
        let voice = GatedVoice()
        let recorder = HeldNudgeTests.Recorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }
        let fired = HeldNudgeTests.Fired()
        let gate = HeldNudgeTests.SleepGate()
        let sink = SpeakerSink(queue: SpeechQueue(player: voice), fireCue: { fired.add($0) },
                               cueCharactersPerSecond: 14, sleep: { await gate.sleep($0) }, history: nil)
        let address = Address(surface: "answer-1", part: "f1")

        _ = await sink.process(Self.text("Reply one."), push: push)
        #expect(await waitUntil(2) { voice.playing == 1 })
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        _ = await sink.process(
            TTSTextFrame(chunk: SpeechChunk(text: "The importer copies every row, then it re-mints ids.",
                                            isMidSentence: false),
                         cues: [Cue(offset: 28, address: address)]),
            push: push)
        voice.release()   // reply one played; the queued reply's chunk starts
        #expect(await waitUntil(2) { gate.durations.count == 1 }, "the cue waits for its words")
        voice.release()   // the queue is idle: reply one's close comes back
        #expect(await waitUntil(2) { await recorder.stoppedUp.count == 1 })
        gate.open()
        #expect(await waitUntil(2) { fired.all == [address] }, "\(fired.all)")
    }
}
