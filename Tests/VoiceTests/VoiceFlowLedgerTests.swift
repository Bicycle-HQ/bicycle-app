import Foundation
import Testing

@testable import Base
@testable import Runtime

/// The judgement half of the flow check, driven with sightings made up here.
@Suite("Voice flow ledger")
struct VoiceFlowLedgerTests {

    /// A ledger describing a run in which every stage did its job.
    static func healthyLedger(transcript: String = "what did the last turn do") -> VoiceFlowLedger {
        var ledger = VoiceFlowLedger()
        for _ in 0..<12 { ledger.record(stage: .microphone, frame: "AudioFrame") }
        ledger.record(stage: .vad, frame: "UserStartedSpeakingFrame")
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .asr, frame: "InterimTranscriptionFrame", text: "what did the")
        ledger.record(stage: .asr, frame: "TranscriptionFrame", text: transcript)
        ledger.record(stage: .llmRequest, frame: "LLMRequestFrame", text: transcript)
        ledger.record(stage: .llmResponse, frame: "LLMResponseStartFrame")
        ledger.record(stage: .llmResponse, frame: "LLMTextFrame", text: "It ran ")
        ledger.record(stage: .llmResponse, frame: "LLMTextFrame", text: "the tests.")
        ledger.record(stage: .chunker, frame: "TTSTextFrame", text: "It ran the tests.")
        // Both copies, as `SpeakerSink` really pushes them: upstream (seen at `.chunker`) and downstream
        // (seen at `.speaker`).
        ledger.record(stage: .chunker, frame: "TTSStartedFrame")
        ledger.record(stage: .speaker, frame: "TTSStartedFrame")
        ledger.record(stage: .chunker, frame: "SpokenTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "LLMResponseEndFrame")
        ledger.record(stage: .speaker, frame: "TTSStoppedFrame")
        ledger.record(stage: .trace, frame: "OutcomeFrame")
        return ledger
    }

    @Test("a complete run passes every row")
    func completeRunPasses() {
        let audit = VoiceFlowAudit(
            ledger: Self.healthyLedger(), expectedTranscript: "what did the last turn do")
        #expect(audit.passed)
        #expect(audit.stoppedAt == nil)
        #expect(audit.rows.count == 7)
        #expect(audit.transcript == "what did the last turn do")
    }

    /// **The case this whole harness was written for.** The shipped defect produced a `TranscriptionFrame` on
    /// every turn and put nothing in it; `hearing("") → thinking → hearing("")`, forever.
    @Test("a TranscriptionFrame with empty text fails at the ASR row")
    func emptyTranscriptFails() {
        var ledger = VoiceFlowLedger()
        for _ in 0..<12 { ledger.record(stage: .microphone, frame: "AudioFrame") }
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .asr, frame: "TranscriptionFrame", text: "")

        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(!audit.passed)
        #expect(audit.stoppedAt == .asr)
        #expect(audit.transcript.isEmpty)
        #expect(audit.rows[2].result.detail.contains("EMPTY"))
        // And the row BEFORE it is still met — "how far did it get" is the report, not a bare pass/fail.
        #expect(audit.rows[1].result.isMet)
    }

    @Test("a transcript of the wrong sentence fails even though it is non-empty")
    func wrongWordsFail() {
        let ledger = Self.healthyLedger(transcript: "the quick brown fox jumped over")
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(!audit.passed)
        #expect(audit.stoppedAt == .asr)
        #expect(audit.transcript == "the quick brown fox jumped over")
    }

    @Test("punctuation and casing the model adds do not count as a mismatch")
    func punctuationTolerated() {
        let ledger = Self.healthyLedger(transcript: "What did the last turn do?")
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.passed)
    }

    @Test("no AudioFrame stops the report at the microphone")
    func noAudioStopsAtMicrophone() {
        var ledger = VoiceFlowLedger()
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "anything")
        #expect(audit.stoppedAt == .microphone)
    }

    @Test("a request that came back with no deltas stops at the LLM")
    func noDeltasStopsAtLLM() {
        var ledger = Self.healthyLedger()
        ledger = Self.strip(ledger, frame: "LLMTextFrame")
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.stoppedAt == .llmRequest)
        #expect(audit.rows[3].result.detail.contains("no LLMTextFrame came back"))
    }

    /// A chunker that only flushed at the end of the response emits both frames and is still broken: every
    /// bit of the streaming head start it exists to buy has been thrown away.
    @Test("a TTSTextFrame that arrives after LLMResponseEndFrame fails the chunker row")
    func chunkerOrderingMatters() {
        var ledger = VoiceFlowLedger()
        for _ in 0..<12 { ledger.record(stage: .microphone, frame: "AudioFrame") }
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .asr, frame: "TranscriptionFrame", text: "what did the last turn do")
        ledger.record(stage: .llmRequest, frame: "LLMRequestFrame")
        ledger.record(stage: .llmResponse, frame: "LLMTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "LLMResponseEndFrame")
        ledger.record(stage: .chunker, frame: "TTSTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "TTSStartedFrame")
        ledger.record(stage: .speaker, frame: "TTSStartedFrame")
        ledger.record(stage: .chunker, frame: "SpokenTextFrame", text: "It ran the tests.")
        ledger.record(stage: .trace, frame: "OutcomeFrame")

        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.stoppedAt == .chunker)
        #expect(audit.rows[4].result.detail.contains("AFTER"))
    }

    @Test("TTSStartedFrame with nothing spoken fails the speaker row")
    func startedButNeverSpoke() {
        let ledger = Self.strip(Self.healthyLedger(), frame: "SpokenTextFrame")
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.stoppedAt == .speaker)
    }

    /// Invariant I3: an `OutcomeFrame` exactly once PER STARTED TURN.
    @Test("a second OutcomeFrame for one turn fails the trace row as loudly as none")
    func outcomeMustBeOncePerTurn() {
        var twice = Self.healthyLedger()
        twice.record(stage: .trace, frame: "OutcomeFrame")
        let auditTwice = VoiceFlowAudit(ledger: twice, expectedTranscript: "what did the last turn do")
        #expect(auditTwice.stoppedAt == .trace)
        #expect(auditTwice.rows[6].result.detail.contains("I3"))

        let none = Self.strip(Self.healthyLedger(), frame: "OutcomeFrame")
        let auditNone = VoiceFlowAudit(ledger: none, expectedTranscript: "what did the last turn do")
        #expect(auditNone.stoppedAt == .trace)
    }

    /// The correction the first live run forced.
    @Test("several turns each owed an outcome satisfy I3")
    func multipleTurnsEachOwedAnOutcome() {
        var ledger = Self.healthyLedger()
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .trace, frame: "OutcomeFrame")
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .trace, frame: "OutcomeFrame")

        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.passed)
        #expect(audit.rows[6].result.detail.contains("3 OutcomeFrame(s) for 3 turn(s)"))
    }

    /// The other correction the first live run forced.
    @Test("the downstream TTSStartedFrame arriving late at its own tap is not a failure")
    func orderingIsJudgedAtOneTapOnly() {
        var ledger = VoiceFlowLedger()
        for _ in 0..<12 { ledger.record(stage: .microphone, frame: "AudioFrame") }
        ledger.record(stage: .vad, frame: "UserStoppedSpeakingFrame")
        ledger.record(stage: .asr, frame: "TranscriptionFrame", text: "what did the last turn do")
        ledger.record(stage: .llmRequest, frame: "LLMRequestFrame")
        ledger.record(stage: .llmResponse, frame: "LLMTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "TTSTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "TTSStartedFrame")            // upstream copy
        ledger.record(stage: .chunker, frame: "SpokenTextFrame", text: "It ran the tests.")
        ledger.record(stage: .chunker, frame: "LLMResponseEndFrame")
        ledger.record(stage: .speaker, frame: "TTSStartedFrame")            // downstream copy, LATER
        ledger.record(stage: .trace, frame: "OutcomeFrame")

        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.passed)
    }

    /// But a genuine inversion — nothing spoken before the speaker ever announced it started, at the one tap
    /// where both are visible — still fails.
    @Test("a real inversion at the shared tap still fails the speaker row")
    func realInversionStillFails() {
        var ledger = Self.strip(Self.healthyLedger(), frame: "TTSStartedFrame")
        ledger.record(stage: .speaker, frame: "TTSStartedFrame")
        ledger.record(stage: .chunker, frame: "TTSStartedFrame")   // after the SpokenTextFrame
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: "what did the last turn do")
        #expect(audit.stoppedAt == .speaker)
        #expect(audit.rows[5].result.detail.contains("same tap"))
    }

    // MARK: Transcript comparison

    @Test("recall counts the fixture's words, with multiplicity")
    func recallCountsWithMultiplicity() {
        #expect(VoiceFlowTranscript.recall(expected: "no no", heard: "no") == 0.5)
        #expect(VoiceFlowTranscript.recall(expected: "no no", heard: "no no") == 1.0)
        #expect(VoiceFlowTranscript.recall(expected: "stop", heard: "") == 0.0)
    }

    @Test("a longer reply containing the fixture still scores full recall")
    func extraWordsDoNotPenalise() {
        #expect(VoiceFlowTranscript.recall(
            expected: "dispatch that", heard: "Okay, dispatch that, please.") == 1.0)
    }

    @Test("words strips punctuation and case but keeps disfluencies")
    func wordsNormalisation() {
        #expect(VoiceFlowTranscript.words("so the thing is... uh... the tests are green now")
            == ["so", "the", "thing", "is", "uh", "the", "tests", "are", "green", "now"])
    }

    // MARK: Helpers

    /// A copy of `ledger` with every sighting of `frame` removed.
    static func strip(_ ledger: VoiceFlowLedger, frame: String) -> VoiceFlowLedger {
        var stripped = VoiceFlowLedger()
        for sighting in ledger.sightings where sighting.frame != frame {
            stripped.record(stage: sighting.stage, frame: sighting.frame, text: sighting.text)
        }
        return stripped
    }
}
