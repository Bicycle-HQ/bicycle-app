import Foundation
import Testing
@testable import Base
@testable import Runtime

/// One timing line per spoken turn.
struct TurnTimingTests {
    static let op1 = UUID(uuidString: "6F9A2C1E-0000-4000-8000-000000000001")!
    static let op2 = UUID(uuidString: "6F9A2C1E-0000-4000-8000-000000000002")!

    @Test("a full turn gives the exact line once its first audio plays")
    func fullTurn() {
        var timing = TurnTiming()
        #expect(timing.record(.stopped(silenceSeconds: 0.6), at: 10.05).isEmpty)
        #expect(timing.record(.final(operationID: Self.op1, stoppedAt: 10.0), at: 10.2).isEmpty)
        #expect(timing.record(.replyStarted(turnID: Self.op1), at: 10.25).isEmpty)
        #expect(timing.record(.firstToken(turnID: Self.op1), at: 10.5).isEmpty)
        #expect(timing.record(.ttsStarted, at: 10.7).isEmpty)
        let lines = timing.record(.audio, at: 10.9)
        #expect(lines == ["turn timing op=\(Self.op1.uuidString) silence=600 stop_to_final=200"
            + " final_to_token=300 token_to_audio=400 stop_to_audio=900 stop_to_tts=700 plan=unknown end=audio"])
        // Once per turn: later chunks and the reply's end write nothing more.
        #expect(timing.record(.audio, at: 11.5).isEmpty)
        #expect(timing.record(.ttsStopped, at: 12.0).isEmpty)
    }

    @Test("the stop is the ASR's stamp, not the stop's late arrival at the tail")
    func stopIsTheASRStamp() {
        var timing = TurnTiming()
        // The stop reached the tail behind a busy node, after the final.
        timing.record(.stopped(silenceSeconds: 0.3), at: 5.4)
        timing.record(.final(operationID: Self.op1, stoppedAt: 5.0), at: 5.15)
        timing.record(.replyStarted(turnID: Self.op1), at: 5.5)
        timing.record(.ttsStarted, at: 5.8)
        let lines = timing.record(.ttsStopped, at: 7.0)
        // No first-token or device-audio signal: those say unknown, and the line is written when the reply ends.
        #expect(lines == ["turn timing op=\(Self.op1.uuidString) silence=300 stop_to_final=150"
            + " final_to_token=unknown token_to_audio=unknown stop_to_audio=unknown stop_to_tts=800"
            + " plan=unknown end=reply_end"])
    }

    @Test("a second stop writes the first turn as superseded and takes none of its times")
    func secondStopSupersedes() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.4), at: 20.0)
        timing.record(.final(operationID: Self.op1, stoppedAt: 20.0), at: 20.1)
        timing.record(.replyStarted(turnID: Self.op1), at: 20.2)
        timing.record(.firstToken(turnID: Self.op1), at: 20.5)
        let first = timing.record(.stopped(silenceSeconds: 0.5), at: 21.0)
        #expect(first == ["turn timing op=\(Self.op1.uuidString) silence=400 stop_to_final=100"
            + " final_to_token=400 token_to_audio=unknown stop_to_audio=unknown stop_to_tts=unknown"
            + " plan=unknown end=superseded"])
        timing.record(.final(operationID: Self.op2, stoppedAt: 21.0), at: 21.3)
        // Turn 1's reply still plays: it is nobody's now.
        timing.record(.ttsStarted, at: 21.4)
        #expect(timing.record(.audio, at: 21.6).isEmpty)
        timing.record(.ttsStopped, at: 22.0)
        // Turn 2's own reply.
        timing.record(.replyStarted(turnID: Self.op2), at: 22.1)
        timing.record(.firstToken(turnID: Self.op2), at: 22.3)
        timing.record(.ttsStarted, at: 22.5)
        let second = timing.record(.audio, at: 22.8)
        #expect(second == ["turn timing op=\(Self.op2.uuidString) silence=500 stop_to_final=300"
            + " final_to_token=1000 token_to_audio=500 stop_to_audio=1800 stop_to_tts=1500 plan=unknown end=audio"])
    }

    @Test("a reply that names no spoken turn credits nothing")
    func unknownTurnCreditsNothing() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.4), at: 30.0)
        timing.record(.final(operationID: Self.op1, stoppedAt: 30.0), at: 30.1)
        // A typed turn's reply, and a reply with no turn at all.
        timing.record(.replyStarted(turnID: Self.op2), at: 30.2)
        timing.record(.firstToken(turnID: Self.op2), at: 30.3)
        timing.record(.ttsStarted, at: 30.4)
        #expect(timing.record(.audio, at: 30.5).isEmpty)
        #expect(timing.record(.ttsStopped, at: 30.9).isEmpty)
        timing.record(.replyStarted(turnID: nil), at: 31.0)
        timing.record(.ttsStarted, at: 31.1)
        #expect(timing.record(.audio, at: 31.2).isEmpty)
        // A final with no stop before it opens nothing.
        var fresh = TurnTiming()
        fresh.record(.final(operationID: Self.op1, stoppedAt: 0.9), at: 1.0)
        fresh.record(.replyStarted(turnID: Self.op1), at: 1.1)
        fresh.record(.ttsStarted, at: 1.2)
        #expect(fresh.record(.audio, at: 1.3).isEmpty)
    }

    @Test("a barge-in before audio writes the turn, and later sound completes nothing")
    func interruptedBeforeAudio() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.4), at: 70.0)
        timing.record(.final(operationID: Self.op1, stoppedAt: 70.0), at: 70.2)
        timing.record(.replyStarted(turnID: Self.op1), at: 70.3)
        timing.record(.firstToken(turnID: Self.op1), at: 70.6)
        let cut = timing.record(.interrupted, at: 70.8)
        #expect(cut == ["turn timing op=\(Self.op1.uuidString) silence=400 stop_to_final=200"
            + " final_to_token=400 token_to_audio=unknown stop_to_audio=unknown stop_to_tts=unknown"
            + " plan=unknown end=interrupted"])
        timing.record(.ttsStarted, at: 71.0)
        #expect(timing.record(.audio, at: 71.2).isEmpty)
        #expect(timing.record(.interrupted, at: 71.3).isEmpty)
    }

    @Test("the plan source is set by the hook, by operation id, and defaults to unknown")
    func planSource() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.3), at: 80.0)
        timing.record(.final(operationID: Self.op1, stoppedAt: 80.0), at: 80.1)
        timing.record(.plan(.speculative, operationID: Self.op2), at: 80.12)
        timing.record(.plan(.pause, operationID: Self.op1), at: 80.15)
        timing.record(.replyStarted(turnID: Self.op1), at: 80.2)
        timing.record(.ttsStarted, at: 80.4)
        let lines = timing.record(.audio, at: 80.8)
        #expect(lines.first?.contains(" plan=pause ") == true)
    }

    @Test("a stop that never got a transcript is written as no_final by the next")
    func unansweredStopIsWrittenByTheNext() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.3), at: 90.0)
        let lines = timing.record(.stopped(silenceSeconds: 0.3), at: 91.0)
        #expect(lines == ["turn timing op=none silence=300 stop_to_final=unknown final_to_token=unknown"
            + " token_to_audio=unknown stop_to_audio=unknown stop_to_tts=unknown plan=unknown end=no_final"])
    }

    // MARK: - The structured record behind each line (telemetry)

    @Test("each completed turn is a record whose line is the line record(_:at:) returns")
    func recordsCarryTheFields() {
        var timing = TurnTiming()
        #expect(timing.records(.stopped(silenceSeconds: 0.6), at: 10.05).isEmpty)
        timing.records(.final(operationID: Self.op1, stoppedAt: 10.0), at: 10.2)
        timing.records(.plan(.pause, operationID: Self.op1), at: 10.22)
        timing.records(.replyStarted(turnID: Self.op1), at: 10.25)
        timing.records(.firstToken(turnID: Self.op1), at: 10.5)
        timing.records(.ttsStarted, at: 10.7)
        let records = timing.records(.audio, at: 10.9)
        #expect(records == [TurnTiming.Record(
            operationID: Self.op1, silenceMs: 600, stopToFinalMs: 200, finalToTokenMs: 300,
            tokenToAudioMs: 400, stopToAudioMs: 900, stopToTTSMs: 700, plan: "pause", end: .audio)])
        #expect(records.map(\.line) == ["turn timing op=\(Self.op1.uuidString) silence=600 stop_to_final=200"
            + " final_to_token=300 token_to_audio=400 stop_to_audio=900 stop_to_tts=700 plan=pause end=audio"])
    }

    @Test("a record's line is byte-identical to the golden format, unknowns and all")
    func recordLineGolden() {
        let record = TurnTiming.Record(
            operationID: nil, silenceMs: 300, stopToFinalMs: nil, finalToTokenMs: nil,
            tokenToAudioMs: nil, stopToAudioMs: nil, stopToTTSMs: nil, plan: nil, end: .noFinal)
        #expect(record.line == "turn timing op=none silence=300 stop_to_final=unknown final_to_token=unknown"
            + " token_to_audio=unknown stop_to_audio=unknown stop_to_tts=unknown plan=unknown end=no_final")
    }

    @Test("every end has its record: reply_end, interrupted, superseded, no_final")
    func recordEnds() {
        var replyEnd = TurnTiming()
        replyEnd.records(.stopped(silenceSeconds: 0.3), at: 5.4)
        replyEnd.records(.final(operationID: Self.op1, stoppedAt: 5.0), at: 5.15)
        replyEnd.records(.replyStarted(turnID: Self.op1), at: 5.5)
        replyEnd.records(.ttsStarted, at: 5.8)
        #expect(replyEnd.records(.ttsStopped, at: 7.0) == [TurnTiming.Record(
            operationID: Self.op1, silenceMs: 300, stopToFinalMs: 150, finalToTokenMs: nil,
            tokenToAudioMs: nil, stopToAudioMs: nil, stopToTTSMs: 800, plan: nil, end: .replyEnd)])

        var cut = TurnTiming()
        cut.records(.stopped(silenceSeconds: 0.4), at: 70.0)
        cut.records(.final(operationID: Self.op1, stoppedAt: 70.0), at: 70.2)
        cut.records(.replyStarted(turnID: Self.op1), at: 70.3)
        cut.records(.firstToken(turnID: Self.op1), at: 70.6)
        #expect(cut.records(.interrupted, at: 70.8) == [TurnTiming.Record(
            operationID: Self.op1, silenceMs: 400, stopToFinalMs: 200, finalToTokenMs: 400,
            tokenToAudioMs: nil, stopToAudioMs: nil, stopToTTSMs: nil, plan: nil, end: .interrupted)])

        var superseded = TurnTiming()
        superseded.records(.stopped(silenceSeconds: 0.4), at: 20.0)
        superseded.records(.final(operationID: Self.op1, stoppedAt: 20.0), at: 20.1)
        superseded.records(.plan(.speculative, operationID: Self.op1), at: 20.15)
        #expect(superseded.records(.stopped(silenceSeconds: 0.5), at: 21.0) == [TurnTiming.Record(
            operationID: Self.op1, silenceMs: 400, stopToFinalMs: 100, finalToTokenMs: nil,
            tokenToAudioMs: nil, stopToAudioMs: nil, stopToTTSMs: nil, plan: "speculative", end: .superseded)])

        var noFinal = TurnTiming()
        noFinal.records(.stopped(silenceSeconds: nil), at: 90.0)
        #expect(noFinal.records(.stopped(silenceSeconds: 0.3), at: 91.0) == [TurnTiming.Record(
            operationID: nil, silenceMs: nil, stopToFinalMs: nil, finalToTokenMs: nil,
            tokenToAudioMs: nil, stopToAudioMs: nil, stopToTTSMs: nil, plan: nil, end: .noFinal)])
        #expect(TurnTiming.Record.End.allCases.map(\.rawValue)
            == ["audio", "reply_end", "interrupted", "superseded", "no_final"])
    }

    @Test("a laser turn says how the laser went: laser=text or laser=image; a turn without it says nothing")
    func laserMode() {
        var timing = TurnTiming()
        timing.record(.stopped(silenceSeconds: 0.6), at: 10.05)
        timing.record(.final(operationID: Self.op1, stoppedAt: 10.0), at: 10.2)
        timing.record(.laser(.text), at: 10.21)
        timing.record(.replyStarted(turnID: Self.op1), at: 10.25)
        timing.record(.firstToken(turnID: Self.op1), at: 10.5)
        timing.record(.ttsStarted, at: 10.7)
        let lines = timing.record(.audio, at: 10.9)
        #expect(lines.first?.hasSuffix(" end=audio laser=text") == true)

        timing.record(.stopped(silenceSeconds: 0.6), at: 20.05)
        timing.record(.final(operationID: Self.op2, stoppedAt: 20.0), at: 20.2)
        timing.record(.replyStarted(turnID: Self.op2), at: 20.25)
        timing.record(.ttsStarted, at: 20.7)
        let plain = timing.record(.audio, at: 20.9)
        #expect(plain.first?.hasSuffix(" end=audio") == true)
    }
}
