import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import CanvasAssembly
@testable import TestSupport

// A show cue is attached to the chunk whose words it cues, at the chunker's own position when the cue
// arrives, and fires when that chunk's audio starts (plus its intra-chunk offset at the speaking rate), never
// when the text arrives.
struct CueTimingTests {

    // MARK: - Rig

    static let island = "answer-1"
    static func address(_ key: String) -> Address { Address(surface: island, part: key) }
    static func show(_ key: String) -> CueFrame { CueFrame(kind: .show(address(key)), offset: 0) }

    actor Recorder {
        private(set) var frames: [any Frame] = []
        func record(_ frame: any Frame) { frames.append(frame) }
        var spoken: [TTSTextFrame] { frames.compactMap { $0 as? TTSTextFrame } }
    }

    static func push(_ recorder: Recorder) -> Push { Push { frame, _ in await recorder.record(frame) } }

    /// Runs frames through the chunker node; returns everything it pushed or passed.
    static func chunk(_ frames: [any Frame],
                      makeChunker: @escaping @Sendable () -> SpeechChunker = { SpeechChunker() }) async
        -> [any Frame] {
        let processor = SpeechChunkerProcessor(makeChunker: makeChunker)
        let recorder = Recorder()
        for frame in frames {
            if await processor.process(frame, push: push(recorder)) == .pass { await recorder.record(frame) }
        }
        return await recorder.frames
    }

    static func spoken(_ frames: [any Frame]) -> [(text: String, cues: [Cue])] {
        frames.compactMap { $0 as? TTSTextFrame }.map { ($0.chunk.text, $0.cues) }
    }

    // MARK: - PendingCues (pure)

    @Test("14 (pure): a cue at a chunk's start attaches at offset 0")
    func pendingCueAtStart() {
        var cues = PendingCues()
        cues.add(Self.address("f1"), held: 0)
        #expect(cues.attach(to: "Second one.") == [Cue(offset: 0, address: Self.address("f1"))])
        #expect(cues.attach(to: "Third one.") == [], "attached once, then gone")
    }

    @Test("a cue that lands exactly at a chunk's end attaches at offset 0 of the next chunk")
    func pendingCueAtChunkEnd() {
        var cues = PendingCues()
        cues.add(Self.address("f1"), held: 10)
        #expect(cues.attach(to: "First one.") == [])
        #expect(cues.attach(to: "Second one.") == [Cue(offset: 0, address: Self.address("f1"))])
    }

    @Test("a cue inside a chunk attaches at its intra-chunk offset; dropAll counts what is left")
    func pendingCueInsideAndDropped() {
        var cues = PendingCues()
        cues.add(Self.address("f1"), held: 4)
        cues.add(Self.address("f2"), held: 40)
        #expect(cues.attach(to: "It copies the rows.") == [Cue(offset: 4, address: Self.address("f1"))])
        #expect(cues.dropAll() == 1)
        #expect(cues.dropAll() == 0)
    }

    // MARK: - SpeechChunkerProcessor (tests 14–17, carries 1 and 2)

    @Test("14: a cue at a sentence start goes to offset 0 of that sentence's chunk")
    func cueAtSentenceStart() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "First one. "), Self.show("f1"), LLMTextFrame(delta: "Second one. "),
            LLMResponseEndFrame(stopReason: nil),
        ])
        let spoken = Self.spoken(frames)
        #expect(spoken.map(\.text) == ["First one.", "Second one."])
        #expect(spoken.map(\.cues) == [[], [Cue(offset: 0, address: Self.address("f1"))]])
        #expect(!frames.contains { $0 is CueFrame }, "a show cue stops at the chunker")
    }

    @Test("15: a cue mid-sentence lands in the right chunk at the right intra offset")
    func cueMidSentence() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "It copies the rows "), Self.show("f1"), LLMTextFrame(delta: "and re-mints ids. "),
            LLMResponseEndFrame(stopReason: nil),
        ], makeChunker: { SpeechChunker(firstChunkCharacters: 10) })
        let spoken = Self.spoken(frames)
        #expect(spoken.map(\.text) == ["It copies", "the rows and re-mints ids."])
        // "the rows " is nine characters: the cue is on "and".
        #expect(spoken.map(\.cues) == [[], [Cue(offset: 9, address: Self.address("f1"))]])
    }

    @Test("16: a cue after the reply's last character is dropped at the reply's end")
    func cueAfterLastCharacterDropped() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "Done here. "), Self.show("f1"), LLMResponseEndFrame(stopReason: nil),
            LLMTextFrame(delta: "Next reply. "), LLMResponseEndFrame(stopReason: nil),
        ])
        let spoken = Self.spoken(frames)
        #expect(spoken.map(\.text) == ["Done here.", "Next reply."])
        #expect(spoken.allSatisfy { $0.cues.isEmpty }, "\(spoken.map(\.cues))")
    }

    @Test("17: with word granularity the cue lands at offset 0 of the word after the marker")
    func cueOnWordGranularity() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "Look at "), Self.show("f1"), LLMTextFrame(delta: "the guard. "),
            LLMResponseEndFrame(stopReason: nil),
        ], makeChunker: { SpeechChunker(granularity: .word) })
        let spoken = Self.spoken(frames)
        #expect(spoken.map(\.text) == ["Look", "at", "the", "guard."])
        #expect(spoken.map(\.cues) == [[], [], [Cue(offset: 0, address: Self.address("f1"))], []])
    }

    @Test("carry 1: a CueFrame's own offset is never read; position comes from the chunker")
    func cueFrameOffsetIgnored() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "First one. "),
            CueFrame(kind: .show(Self.address("f1")), offset: 999),
            LLMTextFrame(delta: "Second one. "), LLMResponseEndFrame(stopReason: nil),
        ])
        #expect(Self.spoken(frames).map(\.cues) == [[], [Cue(offset: 0, address: Self.address("f1"))]])
    }

    @Test("carry 2: a cue pending at a text block's end is dropped, not moved to the next block")
    func cuePendingAtBlockEndDropped() async {
        let frames = await Self.chunk([
            LLMTextFrame(delta: "Intro "), Self.show("f1"), LLMTextBlockEndFrame(),
            LLMTextFrame(delta: "Next block. "), LLMResponseEndFrame(stopReason: nil),
        ])
        let spoken = Self.spoken(frames)
        #expect(spoken.map(\.text) == ["Intro", "Next block."])
        #expect(spoken.allSatisfy { $0.cues.isEmpty }, "\(spoken.map(\.cues))")
    }

    @Test("a cue pending at a confirmation request is dropped")
    func cuePendingAtConfirmationDropped() async {
        let processor = SpeechChunkerProcessor()
        let recorder = Recorder()
        _ = await processor.process(LLMTextFrame(delta: "Done. "), push: Self.push(recorder))
        _ = await processor.process(Self.show("f1"), push: Self.push(recorder))
        _ = await processor.process(
            ConfirmationRequestFrame(brief: "x"),
            push: Self.push(recorder))
        _ = await processor.process(LLMTextFrame(delta: "Later. "), push: Self.push(recorder))
        #expect(await recorder.spoken.allSatisfy { $0.cues.isEmpty })
    }

    // MARK: - Firing (tests 18, 19, Q11, Q8)

    /// A streaming player whose per-chunk start the test fires by hand.
    actor StartGatedPlayer: ReplyStreamingUtterancePlaying {
        private(set) var texts: [String] = []
        private var starts: [@Sendable () -> Void] = []

        func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
            onStart()
            return true
        }
        func enqueueReply(_ chunk: SpeechChunk) async {
            Issue.record("the untagged enqueueReply was reached")
        }
        /// Reached only when the queue drops the start: the chunk is recorded with a start that does nothing.
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            texts.append(chunk.text)
            starts.append({})
        }
        func enqueueReply(_ chunk: SpeechChunk, tag: UtteranceTag,
                          onStarted: @escaping @Sendable () -> Void,
                          onPlayed: @escaping @Sendable (UtterancePlayback) -> Void) async {
            texts.append(chunk.text)
            starts.append(onStarted)
        }
        func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {}
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            Issue.record("streaming player unexpectedly received play(_:)")
        }
        func cancelCurrent() async {}

        func start(_ index: Int) { if starts.indices.contains(index) { starts[index]() } }
    }

    final class Fired: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [Address] = []
        func add(_ address: Address) { lock.lock(); items.append(address); lock.unlock() }
        var all: [Address] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// A `sleep` that records what it was asked for and returns only when the test opens it.
    final class SleepGate: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [Duration] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private var isOpen = false
        var durations: [Duration] { lock.lock(); defer { lock.unlock() }; return asked }
        func sleep(_ duration: Duration) async {
            await withCheckedContinuation { continuation in
                lock.lock()
                asked.append(duration)
                if isOpen { lock.unlock(); continuation.resume(); return }
                waiting.append(continuation)
                lock.unlock()
            }
        }
        func open() {
            lock.lock()
            isOpen = true
            let resumed = waiting
            waiting.removeAll()
            lock.unlock()
            for continuation in resumed { continuation.resume() }
        }
    }

    static let ignore = Push { _, _ in }
    static func text(_ text: String, _ cues: [Cue] = []) -> TTSTextFrame {
        TTSTextFrame(chunk: SpeechChunk(text: text, isMidSentence: false), cues: cues)
    }

    @Test("18: a cue on chunk 2 fires on chunk 2's start, not when its text arrives")
    func cueFiresOnChunkStart() async {
        let player = StartGatedPlayer()
        let fired = Fired()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) }, history: nil)
        _ = await sink.process(Self.text("First part."), push: Self.ignore)
        _ = await sink.process(Self.text("Second part.", [Cue(offset: 0, address: Self.address("f1"))]),
                               push: Self.ignore)
        #expect(await player.texts == ["First part.", "Second part."])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fired.all.isEmpty, "the text arrived; its audio has not started")

        await player.start(1)
        #expect(await waitUntil(2) { fired.all == [Self.address("f1")] }, "\(fired.all)")
    }

    @Test("19: a barge-in before chunk 2 starts means its cue never fires")
    func bargeInCancelsUnfiredCue() async {
        let player = StartGatedPlayer()
        let fired = Fired()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) }, history: nil)
        _ = await sink.process(Self.text("First part."), push: Self.ignore)
        _ = await sink.process(Self.text("Second part.", [Cue(offset: 0, address: Self.address("f1"))]),
                               push: Self.ignore)
        await sink.interrupted(push: Self.ignore)

        await player.start(1)   // a stale start from the cut reply
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fired.all.isEmpty)
    }

    @Test("Q11: a mid-chunk cue fires offset ÷ rate after the chunk starts; a barge-in while waiting cancels it")
    func midChunkCueWaitsForItsWords() async {
        let player = StartGatedPlayer()
        let fired = Fired()
        let gate = SleepGate()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) },
                               cueCharactersPerSecond: 14, sleep: { await gate.sleep($0) }, history: nil)
        _ = await sink.process(
            Self.text("The importer copies every row, then it re-mints ids.",
                      [Cue(offset: 28, address: Self.address("f1"))]),
            push: Self.ignore)
        #expect(await waitUntil(2) { gate.durations.count == 1 })
        #expect(fired.all.isEmpty, "the cued words have not been reached yet")
        // The sleep asked through the seam is offset ÷ rate (28 ÷ 14 = 2 s) less the hop from the chunk's
        // start to the sink, which grows under load; the margin only rules out a delay that is not the cue's
        // own.
        let asked = gate.durations.first ?? .zero
        #expect(asked > .seconds(1) && asked <= .seconds(2), "\(asked)")
        gate.open()
        #expect(await waitUntil(2) { fired.all == [Self.address("f1")] })

        // The same, cut while it waits.
        let player2 = StartGatedPlayer()
        let fired2 = Fired()
        let gate2 = SleepGate()
        let sink2 = SpeakerSink(queue: SpeechQueue(player: player2), fireCue: { fired2.add($0) },
                                cueCharactersPerSecond: 14, sleep: { await gate2.sleep($0) }, history: nil)
        _ = await sink2.process(
            Self.text("The importer copies every row, then it re-mints ids.",
                      [Cue(offset: 28, address: Self.address("f1"))]),
            push: Self.ignore)
        #expect(await waitUntil(2) { gate2.durations.count == 1 })
        await sink2.interrupted(push: Self.ignore)
        gate2.open()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fired2.all.isEmpty)
    }

    @Test("Q8: on the text-only lane a mid-chunk cue fires as its chunk is shown, with no delay")
    func textOnlyLaneFiresAtOnce() async {
        let fired = Fired()
        let sink = SpeakerSink(queue: SpeechQueue(player: SilentUtterancePlayer()),
                               fireCue: { fired.add($0) }, cueCharactersPerSecond: nil,
                               sleep: { _ in Issue.record("the text-only lane never waits") }, history: nil)
        _ = await sink.process(
            Self.text("The importer copies every row.", [Cue(offset: 20, address: Self.address("f1"))]),
            push: Self.ignore)
        #expect(await waitUntil(2) { fired.all == [Self.address("f1")] })
    }
}
