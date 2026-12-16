import Testing
import Foundation
@testable import Perceive

// — the turn boundary of the EOU streaming adapter.

/// A double with `StreamingEouAsrManager`'s actual split between `finish` and `reset`: `finish` returns and
/// clears the accumulated tokens, `reset` is the only call that also drops the decoder state the next chunk
/// would decode the previous turn's tail out of.
private actor LeftoverTailManager: EouTurnBoundary {
    private(set) var calls: [String] = []
    private var accumulated = "copy paste into the canvas lo"
    /// What the encoder cache plus the RNNT hidden state would decode to on the next chunk, whatever that
    /// chunk contains.
    private var decoderState = "ads"

    func finishTurn() async throws -> String {
        calls.append("finish")
        let text = accumulated
        accumulated = ""
        return text
    }

    func resetTurn() async {
        calls.append("reset")
        decoderState = ""
    }

    func partialTranscript() async -> String {
        calls.append("partial")
        return accumulated.isEmpty ? decoderState : accumulated
    }
}

@Suite("EOU turn boundary")
struct EouTurnBoundaryTests {

    @Test("confirming a turn resets the decoder after finishing it")
    func confirmResetsAfterFinishing() async throws {
        let manager = LeftoverTailManager()

        let text = try await manager.confirmAndResetTurn()

        #expect(text == "copy paste into the canvas lo")
        #expect(await manager.calls == ["finish", "reset"],
                "reset must land after finish: before it, finish still has a transcript to return")
    }

    @Test("nothing of the finished turn is left to report as the next partial")
    func noTailSurvivesTheTurnBoundary() async throws {
        let manager = LeftoverTailManager()

        _ = try await manager.confirmAndResetTurn()

        #expect(await manager.partialTranscript() == "",
                "the undecoded tail of the last word must not reappear as the next turn's partial")
    }
}
