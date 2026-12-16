import Foundation
import Testing
@testable import Base
@testable import TestSupport

// No text ever goes into a session whose input is closed; the sink never joins a reply it already closed;
// every reply and every line has its own start and stop.
struct HeldNudgeFixRound2Tests {

    typealias Rig = HeldNudgeFixRoundTests.Rig
    typealias FixPlayer = HeldNudgeFixRoundTests.FixPlayer

    static func text(_ text: String, owner: String? = nil) -> TTSTextFrame {
        HeldNudgeFixRoundTests.text(text, owner: owner)
    }

    /// The upstream starts and stops, in order.
    static func startsAndStops(_ rig: Rig) async -> [String] {
        await rig.recorder.frames.filter { $0.direction == .upstream }.compactMap { entry in
            if entry.frame is TTSStartedFrame { return "start" }
            if entry.frame is TTSStoppedFrame { return "stop" }
            return nil
        }
    }

    static var rejecting: FixPlayer { FixPlayer(rejectsAfterClose: true) }

    // MARK: - Item 1: the round-1 cases against a player that refuses text after close

    // MARK: - Item 2: never join a reply whose input is closed

    @Test("2a: a dispatch line after the reply's end gets its own start, after the reply's stop")
    func lineAfterEndHasItsOwnStartAndStop() async {
        let rig = Rig(Self.rejecting)
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Here is the answer."))
        await rig.send(Self.text("Here is the answer."))
        await rig.end()
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .append)))
        #expect(rig.player.rejected.isEmpty, "\(rig.player.rejected)")
        #expect(await Self.startsAndStops(rig) == ["start"], "the line's start waits for the reply's stop")
        rig.player.playOut()
        #expect(await waitUntil(2) { rig.player.said.contains("Sending an agent.") }, "\(rig.player.said)")
        #expect(await waitUntil(2) { await Self.startsAndStops(rig) == ["start", "stop", "start"] })
        let opened = await Self.startsAndStops(rig)
        #expect(opened == ["start", "stop", "start"], "\(opened)")
        #expect(rig.speaker.currentFloor != .free, "the line holds the floor while it plays")
        rig.player.playOut()
        #expect(await waitUntil(2) { await Self.startsAndStops(rig) == ["start", "stop", "start", "stop"] })
        let closed = await Self.startsAndStops(rig)
        #expect(closed == ["start", "stop", "start", "stop"], "\(closed)")
        #expect(rig.speaker.currentFloor == .free)
    }

    @Test("2b: a question after the reply's end waits for the reply's stop, then starts its own reply")
    func questionAfterEndHasItsOwnStart() async {
        let rig = Rig(Self.rejecting)
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "Here is the answer."))
        await rig.send(Self.text("Here is the answer."))
        await rig.end()
        await rig.send(Self.text("Allow the agent to edit the file?", owner: "permission-1"))
        #expect(rig.player.rejected.isEmpty, "\(rig.player.rejected)")
        rig.player.playOut()
        #expect(await waitUntil(2) { rig.player.said.contains("Allow the agent to edit the file?") },
                "\(rig.player.said)")
        #expect(await waitUntil(2) { await Self.startsAndStops(rig) == ["start", "stop", "start"] })
        let opened = await Self.startsAndStops(rig)
        #expect(opened == ["start", "stop", "start"], "\(opened)")
    }

    // MARK: - Item 4: the speaker decides the park

    // MARK: - Item 5 and the extra stop

    @Test("5: a reply replaced by a line leaves no empty assistant row at the line's stop")
    func replacedReplyLeavesNoEmptyRow() async {
        let rig = Rig()
        await rig.model(LLMResponseStartFrame())
        await rig.model(LLMTextFrame(delta: "First part. Second part."))
        await rig.send(Self.text("First part."))
        await rig.send(Self.text("Second part."))
        rig.player.report(first: 1)
        _ = await waitUntil(2) { await rig.recorder.count(UtterancePlayedFrame.self, .upstream) == 1 }
        await rig.send(OutcomeFrame(outcome: .dispatched(brief: "b", spoken: "Sending an agent.", announces: .replace)))
        rig.player.playOut()
        #expect(await waitUntil(2) { await rig.recorder.stoppedUp.count == 1 })
        try? await Task.sleep(for: .milliseconds(50))
        let rows = await rig.store.messages.filter { $0.role == .assistant }.map(\.text)
        #expect(rows == ["First part. [not heard from here] Second part."], "\(rows)")
    }
}
