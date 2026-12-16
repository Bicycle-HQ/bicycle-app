import Foundation
import Testing
@testable import Base
@testable import Stage
@testable import TestSupport

// Items 1, 2, 8 and 10 on the marker side; 6, 7 and 11 on the speaker side.
extension CueMarkerTests {

    // MARK: - Item 1: tag-shaped near-misses go whole; prose in brackets is spoken

    @Test("prose in angle brackets is spoken, only the brackets go")
    func proseInBracketsIsSpoken() {
        let result = Self.run(["The 〈논어〉 is old."], table: Self.table(["f1"]))
        #expect(result.text == "The 논어 is old.", "got \(result.text)")
        #expect(result.cues.isEmpty)
        let split = Self.run("The 〈논어〉 is old.".map { String($0) }, table: Self.table(["f1"]))
        #expect(split.text == "The 논어 is old.", "one character at a time: \(split.text)")
    }

    // MARK: - Item 2: mismatched brackets leak nothing

    @Test("a mismatched close after hl: closes the marker")
    func mismatchedCloseCloses() {
        for marker in ["⟨hl:f1>", "<hl:f1⟩", "<hl:f1〉"] {
            let result = Self.run(["a \(marker)b"], table: Self.table(["f1"]))
            #expect(result.text == "a b", "\(marker) gave \(result.text)")
            #expect(result.cues.map(\.0) == [Self.show("f1")], "\(marker)")
        }
    }

    @Test("a stray character before the close removes the whole span, in either bracket")
    func strayCharacterBeforeClose() {
        for marker in ["<hl:f1-2>", "⟨hl:f1-2⟩", "⟨hl:f1-2>"] {
            let result = Self.run(["a \(marker)b"], table: Self.table(["f1"]))
            #expect(result.text == "a b", "\(marker) gave \(result.text)")
            #expect(result.cues.isEmpty, "\(marker)")
        }
    }

    // MARK: - Item 8: a show cue pending at a text block's end is dropped

    @Test("a show cue pending at a text block's end is dropped; a hold is dropped with no cue")
    func showCueDroppedAtBlockEnd() {
        var stream = CueStream(table: Self.table(["f1"]))
        stream.replyStarted()
        _ = stream.feed("Intro ⟨hl:f1⟩")
        _ = stream.blockEnded()
        #expect(stream.feed("Next block.") == [.text("Next block.")])
        #expect(stream.takeDrops().contains { $0.contains("key=f1") && $0.contains("at text block end") })

        var hold = CueStream(table: nil)
        hold.replyStarted()
        _ = hold.feed("Gist. ⟨hold⟩")
        _ = hold.blockEnded()
        #expect(hold.feed("Want more?") == [.text("Want more?")])
    }

    // MARK: - Item 10: a cue for a board that is not on screen

    @Test("a cue for a board that is no longer the active one is dropped")
    @MainActor
    func cueForInactiveBoardDropped() async {
        let registry = CanvasCoordinatorRegistry()
        let id = UUID()
        let coordinator = CanvasCoordinatorRegistryTests.coordinator(id)
        registry.register(coordinator, for: id)
        coordinator.canvas.islands = [CanvasObject(
            id: Self.island, kind: .island, frame: BoardRect(x: 0, y: 0, width: 400, height: 300),
            author: .model, island: CanvasObject.IslandPayload(minimized: false))]
        let address = Address(surface: Self.island, part: "f1")

        let elsewhere = UUID()
        let away = RegistryCueFiring.make(registry: registry, boardID: id, activeBoardID: { elsewhere })
        away(address)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(coordinator.canvas.shownIslandID == nil, "the person is on another board")

        let here = RegistryCueFiring.make(registry: registry, boardID: id, activeBoardID: { id })
        here(address)
        for _ in 0..<40 where coordinator.canvas.shownIslandID == nil {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(coordinator.canvas.shownIslandID == Self.island)
        withExtendedLifetime(coordinator) {}
    }
}

extension CueTimingTests {

    // MARK: - Item 6: a chunk the queue refuses passes its cues on

    @Test("a cue on a chunk that is never spoken moves to the next chunk's start")
    func refusedChunkCarriesItsCues() async {
        let player = StartGatedPlayer()
        let fired = Fired()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) }, history: nil)
        _ = await sink.process(Self.text("First part."), push: Self.ignore)
        _ = await sink.process(Self.text("   ", [Cue(offset: 2, address: Self.address("f1"))]), push: Self.ignore)
        _ = await sink.process(Self.text("Second part."), push: Self.ignore)
        #expect(await player.texts == ["First part.", "Second part."])
        try? await Task.sleep(for: .milliseconds(50))
        #expect(fired.all.isEmpty, "the next chunk has not started")
        await player.start(1)
        #expect(await waitUntil(2) { fired.all == [Self.address("f1")] }, "\(fired.all)")
    }

    // MARK: - Item 7: no cue outlives its reply

    @Test("a mid-chunk cue still waiting when the reply plays out never fires")
    func replyPlayedOutCancelsWaitingCue() async {
        let player = HeldNudgeTests.HoldPlayer()
        let recorder = HeldNudgeTests.Recorder()
        let push = Push { frame, direction in await recorder.record(frame, direction) }
        let fired = Fired()
        let gate = SleepGate()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) },
                               cueCharactersPerSecond: 14, sleep: { await gate.sleep($0) }, history: nil)
        _ = await sink.process(
            Self.text("The importer copies every row, then it re-mints ids.",
                      [Cue(offset: 28, address: Self.address("f1"))]),
            push: push)
        #expect(await waitUntil(2) { gate.durations.count == 1 })
        _ = await sink.process(LLMResponseEndFrame(stopReason: nil), push: push)
        await player.playOut()
        #expect(await waitUntil(2) { await recorder.stoppedUp.count == 1 })
        gate.open()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fired.all.isEmpty, "\(fired.all)")
    }

    @Test("a start from a reply a dispatch line replaced schedules no cue")
    func replacedReplyStartFiresNoCue() async {
        let player = StartGatedPlayer()
        let fired = Fired()
        let sink = SpeakerSink(queue: SpeechQueue(player: player), fireCue: { fired.add($0) }, history: nil)
        _ = await sink.process(Self.text("First part."), push: Self.ignore)
        _ = await sink.process(Self.text("Second part.", [Cue(offset: 0, address: Self.address("f1"))]),
                               push: Self.ignore)
        _ = await sink.process(
            OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .replace)),
            push: Self.ignore)
        #expect(await player.texts.last == "Sending an agent.")

        await player.start(1)   // the cut reply's chunk 2, hopping in late
        try? await Task.sleep(for: .milliseconds(100))
        #expect(fired.all.isEmpty, "\(fired.all)")
    }

    // MARK: - Item 11: a reply frees only its own floor

    @Test("a reply's stop after the next turn claimed the floor leaves that claim alone")
    func lateStopKeepsTheNextClaim() async {
        let rig = HeldNudgeTests.Rig()
        let next = UUID()
        rig.speaker.claimFloor(turn: rig.turn)
        await rig.send(Self.text("Reply one."))
        #expect(rig.speaker.currentFloor == .reply(rig.turn))
        await rig.send(LLMResponseEndFrame(stopReason: nil))
        rig.speaker.claimFloor(turn: next)
        await rig.player.playOut()
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        #expect(rig.speaker.currentFloor == .replyPending(next), "\(rig.speaker.currentFloor)")
    }
}
