import XCTest
@testable import Base
@testable import Perceive
@testable import TestSupport

// Every test drives a real `ProcessorNode`/`Pipeline` through `ScriptedPipeline`, with a fake
// `StreamingTranscribing` standing in for the model.

/// A `StreamingTranscribing` double whose every knob a test can set: scripted volatile readings, what
/// `confirmTranscript` returns (or throws), what `append` throws, and whether `reset` ran.
actor FakeTranscriber: StreamingTranscribing {
    enum FakeError: Error, LocalizedError {
        case boom
        var errorDescription: String? { "the model died mid-decode" }
    }

    private(set) var appended: [CapturedAudio] = []
    private(set) var resetCount = 0
    private(set) var volatileCalls = 0
    private(set) var finalizeCount = 0
    var finalizes = false
    private var volatileReadings: [String]
    private var confirmedResult: Result<String, Error>
    private var appendError: Error?

    init(
        volatileReadings: [String] = [],
        confirmedResult: Result<String, Error> = .success(""),
        appendError: Error? = nil
    ) {
        self.volatileReadings = volatileReadings
        self.confirmedResult = confirmedResult
        self.appendError = appendError
    }

    func setConfirmedResult(_ result: Result<String, Error>) {
        confirmedResult = result
    }

    func append(_ audio: CapturedAudio) async throws {
        if let appendError { throw appendError }
        appended.append(audio)
    }

    func volatileTranscript() async -> String {
        volatileCalls += 1
        guard !volatileReadings.isEmpty else { return "" }
        // Each call consumes the next scripted reading, sticking on the last one once exhausted — matches a
        // real model's "nothing new arrived" behaviour rather than reverting to empty.
        if volatileReadings.count > 1 { return volatileReadings.removeFirst() }
        return volatileReadings[0]
    }

    func confirmTranscript() async throws -> String {
        switch confirmedResult {
        case let .success(text): return text
        case let .failure(error): throw error
        }
    }

    func reset() async {
        resetCount += 1
    }

    func setFinalizes(_ value: Bool) { finalizes = value }

    /// The turn end is a speculative one (the web's eager end of turn).
    var speculative = false
    func setSpeculative(_ value: Bool) { speculative = value }
    func turnEndIsSpeculative() async -> Bool { speculative }

    /// The silence each finalize was told had run at the turn end.
    private(set) var finalizeSilences: [TimeInterval?] = []

    func finalizeTurn(operationID: UUID, silence: TimeInterval?) async -> Bool {
        finalizeSilences.append(silence)
        guard finalizes else { return false }
        finalizeCount += 1
        return true
    }
}

private func audioFrame() -> AudioFrame {
    AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000))
}

final class ASRProcessorTests: XCTestCase {

    // MARK: - the final words leave at once

    actor FinalWords {
        private(set) var heard: [(String, UUID)] = []
        func add(_ words: String, _ operationID: UUID) { heard.append((words, operationID)) }
    }

    func testFinalizeIsToldTheSilenceAtTheTurnEnd() async {
        let transcriber = FakeTranscriber(volatileReadings: ["how does paste work?"],
                                          confirmedResult: .success("how does paste work?"))
        await transcriber.setFinalizes(true)
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.2))
        try? await Task.sleep(for: .milliseconds(200))
        await pipeline.settle()

        let silences = await transcriber.finalizeSilences
        XCTAssertEqual(silences, [0.2])
    }

    /// The final Jev call starts on the final words outside the pipeline, so the recogniser hands them out as
    /// it pushes the transcript.
    func testTheFinalWordsAreHandedOutWithTheTranscriptsOperation() async {
        let transcriber = FakeTranscriber(volatileReadings: ["how does paste work?"],
                                          confirmedResult: .success("how does paste work?"))
        let asr = ASRProcessor(transcriber: transcriber)
        let words = FinalWords()
        await asr.setOnFinalWords { text, operationID in await words.add(text, operationID) }
        let pipeline = await ScriptedPipeline.make([asr, PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        try? await Task.sleep(for: .milliseconds(200))
        await pipeline.settle()

        let heard = await words.heard
        let transcript = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }.first
        XCTAssertEqual(heard.map(\.0), ["how does paste work?"])
        XCTAssertEqual(heard.first?.1, transcript?.operationID)
    }

    /// The web's eager end of turn is speculative: the reply starts, but the final Jev call waits for a real
    /// end of turn (a `TurnResumed` may still follow, and the early call raced its interruption).
    func testASpeculativeTurnEndHandsOutNoFinalWords() async {
        let transcriber = FakeTranscriber(volatileReadings: ["how does paste work"],
                                          confirmedResult: .success("how does paste work"))
        await transcriber.setSpeculative(true)
        let asr = ASRProcessor(transcriber: transcriber)
        let words = FinalWords()
        await asr.setOnFinalWords { text, operationID in await words.add(text, operationID) }
        let pipeline = await ScriptedPipeline.make([asr, PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        try? await Task.sleep(for: .milliseconds(200))
        await pipeline.settle()

        let heard = await words.heard
        let transcript = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }.first
        XCTAssertEqual(transcript?.text, "how does paste work", "the speculative turn is still read")
        XCTAssertTrue(heard.isEmpty, "no early final call on a speculative turn end: \(heard.map(\.0))")
    }

    // MARK: -: the ear waits for a finished sentence

    func testATurnEndingOnAConnectiveWaitsOneMoreWindow() async {
        let transcriber = FakeTranscriber(
            volatileReadings: ["what changes should we do and how would that"],
            confirmedResult: .success("what changes should we do and how would that")
        )
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        // The grace window is real time: 320 ms of it, plus the settle.
        try? await Task.sleep(for: .milliseconds(600))
        await pipeline.settle()

        let calls = await transcriber.volatileCalls
        XCTAssertGreaterThanOrEqual(calls, 2, "the partial ends on \"that\" — the ear must look again")
        let transcripts = await pipeline.tail.frames.compactMap { ($0 as? TranscriptionFrame)?.text }
        XCTAssertEqual(transcripts, ["what changes should we do and how would that"],
                       "nothing more arrived in the window, so the turn commits as it always did")
    }

    func testWordsArrivingInTheGraceWindowHoldTheTurnOpen() async {
        let transcriber = FakeTranscriber(
            volatileReadings: ["what changes should we do and how would that",
                               "what changes should we do and how would that what changes need"],
            confirmedResult: .success("what changes should we do and how would that")
        )
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        try? await Task.sleep(for: .milliseconds(600))
        await pipeline.settle()

        let calls = await transcriber.volatileCalls
        XCTAssertGreaterThanOrEqual(calls, 2, "the ear must have looked again to see the new words")
        let transcripts = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertTrue(transcripts.isEmpty,
                      "the person is still talking — the VAD will end the turn again with the whole sentence")
    }

    /// Sarvam's partial lagged ("…overview of the" → "…overview of the system.") after the person stopped.
    func testAFinalizingRecogniserIsFinalizedOnceAndCommitsWithoutTheGrace() async {
        let transcriber = FakeTranscriber(
            volatileReadings: ["ten thousand feet overview of the",
                               "ten thousand feet overview of the system."],
            confirmedResult: .success("ten thousand feet overview of the system.")
        )
        await transcriber.setFinalizes(true)
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        try? await Task.sleep(for: .milliseconds(600))
        await pipeline.settle()

        let finalized = await transcriber.finalizeCount
        XCTAssertEqual(finalized, 1)
        let transcripts = await pipeline.tail.frames.compactMap { ($0 as? TranscriptionFrame)?.text }
        XCTAssertEqual(transcripts, ["ten thousand feet overview of the system."])
    }

    /// "right" is deliberately not a connective: it ends a spoken sentence about as often as it continues
    /// one, and listing it would charge every turn ending in it an extra window.
    func testATurnEndingOnRightOrOnAnOrdinaryWordCommitsAtOnce() async {
        for (partial, confirmed) in [("paste an image right", "paste an image right"),
                                     ("what is the seed budget", "what is the seed budget")] {
            let transcriber = FakeTranscriber(volatileReadings: [partial],
                                              confirmedResult: .success(confirmed))
            let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                        PassThroughProcessor()])

            await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
            await pipeline.settle()

            let calls = await transcriber.volatileCalls
            XCTAssertEqual(calls, 1, "\(partial) is a finished sentence — nothing waits")
            let transcripts = await pipeline.tail.frames.compactMap { ($0 as? TranscriptionFrame)?.text }
            XCTAssertEqual(transcripts, [confirmed])
        }
    }

    func testTheConnectiveListIsWhatDecides() {
        XCTAssertTrue(SpokenSentence.endsOnAConnective("and how would that"))
        XCTAssertTrue(SpokenSentence.endsOnAConnective("I want to"))
        XCTAssertFalse(SpokenSentence.endsOnAConnective("paste an image right"))
        XCTAssertFalse(SpokenSentence.endsOnAConnective("what is the seed budget"))
        XCTAssertFalse(SpokenSentence.endsOnAConnective("what changes should we do and how?"),
                       "punctuation ends the question before the last word does")
        XCTAssertFalse(SpokenSentence.endsOnAConnective(""))
    }

    // MARK: - Partials

    func testPartialsEmittedContinuouslyWhileSpeechIsInFlight() async {
        let transcriber = FakeTranscriber(volatileReadings: ["hel", "hell", "hello"])
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        await pipeline.push(audioFrame())
        await pipeline.push(audioFrame())
        await pipeline.push(audioFrame())

        let interims = await pipeline.tail.frames.compactMap { $0 as? InterimTranscriptionFrame }
        XCTAssertEqual(interims.map(\.text), ["hel", "hell", "hello"])
        let appendedCount = await transcriber.appended.count
        XCTAssertEqual(appendedCount, 3)
    }

    func testPartialAndFinalShareOperationIDAndNextTurnGetsANewOne() async {
        let transcriber = FakeTranscriber(volatileReadings: ["use Opus"],
                                          confirmedResult: .success("use Opus"))
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        let firstPartials = await pipeline.tail.frames.compactMap { $0 as? InterimTranscriptionFrame }
        let firstFinals = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        let firstID = firstPartials.first?.operationID
        XCTAssertNotNil(firstID)
        XCTAssertEqual(firstFinals.first?.operationID, firstID)

        await transcriber.setConfirmedResult(.success("use Sonnet"))
        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        let allPartials = await pipeline.tail.frames.compactMap { $0 as? InterimTranscriptionFrame }
        let allFinals = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertEqual(allPartials.count, 2)
        XCTAssertEqual(allFinals.count, 2)
        XCTAssertNotEqual(allPartials[1].operationID, firstID)
        XCTAssertEqual(allFinals[1].operationID, allPartials[1].operationID)
    }

    /// Mutation note.
    func testAudioFrameIsForwardedInEveryCase() async {
        // The three paths a call can take: the happy path, the whitespace-only turn end, and the throwing turn end.
        let cases: [(transcriber: FakeTranscriber, expected: String)] = [
            (FakeTranscriber(volatileReadings: ["hel"], confirmedResult: .success("hello")), "TranscriptionFrame"),
            (FakeTranscriber(volatileReadings: ["hel"], confirmedResult: .success("   ")), "OutcomeFrame"),
            (FakeTranscriber(volatileReadings: ["hel"], confirmedResult: .failure(FakeTranscriber.FakeError.boom)), "OutcomeFrame"),
        ]

        for (transcriber, expectedAtTurnEnd) in cases {
            let processor = ASRProcessor(transcriber: transcriber)
            let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])
            await pipeline.push(audioFrame())

            let audioAtTail = await pipeline.tail.frames.contains { $0 is AudioFrame }
            XCTAssertTrue(audioAtTail, "AudioFrame must reach the tail regardless of transcriber outcome")

            // Positive control: the partial is pushed by this processor and by nothing else, so its presence
            // proves the forward above was a decision rather than an empty body's default.
            let partials = await pipeline.tail.frames.compactMap { $0 as? InterimTranscriptionFrame }
            XCTAssertEqual(partials.map(\.text), ["hel"],
                           "the audio was forwarded AND appended — a processor that did neither looks identical without this")

            await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
            let types = await pipeline.tail.types
            XCTAssertTrue(types.contains(expectedAtTurnEnd),
                          "turn end must produce \(expectedAtTurnEnd) on this path, got \(types)")
        }
    }

    // MARK: -: the final transcript's time travels ahead of it

    /// `UserContextAggregator` forwards the transcript behind the request it makes, so the tail sees it after
    /// the reply.
    func testFinalTranscriptIsPrecededByItsTimeStamp() async {
        let transcriber = FakeTranscriber(confirmedResult: .success("dispatch the fix"))
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])
        let before = ProcessInfo.processInfo.systemUptime
        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        let after = ProcessInfo.processInfo.systemUptime

        let frames = await pipeline.tail.frames
        let stampIndex = frames.firstIndex { $0 is FinalTranscriptTimeFrame }
        let finalIndex = frames.firstIndex { $0 is TranscriptionFrame }
        guard let stampIndex, let finalIndex,
              let stamp = frames[stampIndex] as? FinalTranscriptTimeFrame,
              let final = frames[finalIndex] as? TranscriptionFrame else {
            return XCTFail("expected a stamp and a final transcript, got \(await pipeline.tail.types)")
        }
        XCTAssertLessThan(stampIndex, finalIndex)
        XCTAssertEqual(stamp.operationID, final.operationID)
        // The stop is stamped when the ASR receives it, before the final.
        XCTAssertGreaterThanOrEqual(stamp.stoppedAt, before)
        XCTAssertLessThanOrEqual(stamp.stoppedAt, stamp.at)
        XCTAssertLessThanOrEqual(stamp.at, after)
    }

    // MARK: - Turn boundary: exactly one TranscriptionFrame

    func testTurnEndEmitsExactlyOneTranscriptionFrameWithConfirmedText() async {
        let transcriber = FakeTranscriber(confirmedResult: .success("dispatch the fix"))
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))

        let transcriptions = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertEqual(transcriptions.count, 1)
        XCTAssertEqual(transcriptions.first?.text, "dispatch the fix")

        // UserStoppedSpeakingFrame must still reach the tail (TraceProcessor, Q11, opens a TurnTrace per one
        // of these) — the processor's own work is a side effect of receiving it, not a replacement for it.
        let sawTurnEnd = await pipeline.tail.frames.contains { $0 is UserStoppedSpeakingFrame }
        XCTAssertTrue(sawTurnEnd)
    }

    // MARK: - Whitespace-only: the door-slam case

    func testWhitespaceOnlyConfirmationEmitsIdleOutcomeAndNoLLMRequest() async {
        let transcriber = FakeTranscriber(confirmedResult: .success("   \n  "))
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))

        let outcomes = await pipeline.tail.frames.compactMap { $0 as? OutcomeFrame }
        XCTAssertEqual(outcomes.count, 1)
        XCTAssertEqual(outcomes.first?.outcome, .idle)

        let states = await pipeline.tail.frames.compactMap { $0 as? StateFrame }
        XCTAssertTrue(states.contains { $0.state == .listening })

        // No TranscriptionFrame — and since nothing downstream of ASRProcessor exists yet to manufacture an
        // LLMRequestFrame from anything else, asserting neither appeared is the whole of "costs nothing
        // visible".
        let transcriptions = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertTrue(transcriptions.isEmpty)
        let llmRequests = await pipeline.tail.frames.compactMap { $0 as? LLMRequestFrame }
        XCTAssertTrue(llmRequests.isEmpty)
    }

    // MARK: - A throw stays loud

    func testThrowEmitsFailedOutcomeWithNonEmptyReason() async {
        let transcriber = FakeTranscriber(confirmedResult: .failure(FakeTranscriber.FakeError.boom))
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))

        let outcomes = await pipeline.tail.frames.compactMap { $0 as? OutcomeFrame }
        XCTAssertEqual(outcomes.count, 1)
        guard case let .failed(reason) = outcomes.first?.outcome else {
            return XCTFail("expected .failed, got \(String(describing: outcomes.first?.outcome))")
        }
        XCTAssertFalse(reason.isEmpty)

        let states = await pipeline.tail.frames.compactMap { $0 as? StateFrame }
        XCTAssertTrue(states.contains { $0.state == .listening })

        let transcriptions = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertTrue(transcriptions.isEmpty)
    }

    func testAppendThrowAlsoEmitsFailedOutcomeWithNonEmptyReason() async {
        let transcriber = FakeTranscriber(appendError: FakeTranscriber.FakeError.boom)
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        await pipeline.push(audioFrame())

        let outcomes = await pipeline.tail.frames.compactMap { $0 as? OutcomeFrame }
        XCTAssertEqual(outcomes.count, 1)
        guard case let .failed(reason) = outcomes.first?.outcome else {
            return XCTFail("expected .failed, got \(String(describing: outcomes.first?.outcome))")
        }
        XCTAssertFalse(reason.isEmpty)
    }

    // MARK: - Interruption discards the volatile transcript

    func testInterruptedDiscardsVolatileTranscriptSoNewTurnDoesNotInheritHalfOfLast() async {
        let transcriber = FakeTranscriber(confirmedResult: .success("first turn's words"))
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        // First turn: some audio, then the user STOPS the conversation. `.stopped` (and `.superseded`) are
        // the reasons whose half-turn text must die; `.bargeIn` deliberately keeps the session — see
        // `BargeInContinuityTests` for why resetting there lost the head of every interrupting utterance.
        await pipeline.push(audioFrame())
        await pipeline.pipeline.interrupt(reason: .stopped)
        await pipeline.settle()

        let resetCountAfterInterrupt = await transcriber.resetCount
        XCTAssertEqual(resetCountAfterInterrupt, 1, "interrupted(push:) must reset the transcriber")

        // Second turn: the transcriber is reprogrammed as if it were fresh — a real adapter's `reset` would
        // have cleared its own state, so this double models that by only ever returning the SECOND turn's
        // text from here on.
        await transcriber.setConfirmedResult(.success("second turn's words"))
        await pipeline.push(audioFrame())
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))

        let transcriptions = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        // Only the second turn's TranscriptionFrame should ever have reached the tail — the first turn's
        // confirm never ran (it was interrupted before any UserStoppedSpeakingFrame), so this also pins that
        // no stray confirmation slipped through.
        XCTAssertEqual(transcriptions.map(\.text), ["second turn's words"])
    }

    func testBargeInKeepsTheWarmSessionInsteadOfResettingAndReplaying() async {
        let transcriber = FakeTranscriber()
        let processor = ASRProcessor(transcriber: transcriber)
        let pipeline = await ScriptedPipeline.make([processor, PassThroughProcessor()])

        // The chunks the gate fired on have already been decoded by the live session.
        await pipeline.push(audioFrame())
        await pipeline.push(audioFrame())
        await pipeline.push(audioFrame())
        await pipeline.push(UserStartedSpeakingFrame())
        await pipeline.settle()
        await pipeline.pipeline.interrupt(reason: .bargeIn)
        await pipeline.settle()

        let resetCount = await transcriber.resetCount
        let appendedCount = await transcriber.appended.count
        XCTAssertEqual(resetCount, 0, "a barge-in must not destroy the session that decoded it")
        XCTAssertEqual(appendedCount, 3, "no replay: each chunk reaches the model exactly once")
    }

    // MARK: -: a turn that no turn end reaches

    private func levelFrame(_ amplitude: Float) -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: amplitude, count: 4_096),
                                        sampleRate: 16_000))
    }

    /// Words heard, words frozen, room quiet by level: the ASR ends the turn itself.
    func testFrozenPartialOverQuietAudioEndsTheTurn() async {
        let transcriber = FakeTranscriber(volatileReadings: ["find it."],
                                          confirmedResult: .success("find it."))
        await transcriber.setFinalizes(true)
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(levelFrame(0.1))
        let chunkSeconds = 4_096.0 / 16_000.0
        let quietChunks = Int((ASRProcessor.frozenPartialBackstopSeconds / chunkSeconds).rounded(.up)) + 1
        for _ in 0..<quietChunks { await pipeline.push(levelFrame(0)) }
        await pipeline.settle()

        let types = await pipeline.tail.types
        XCTAssertEqual(types.filter { $0 == "UserStoppedSpeakingFrame" }.count, 1)
        let transcripts = await pipeline.tail.frames.compactMap { ($0 as? TranscriptionFrame)?.text }
        XCTAssertEqual(transcripts, ["find it."])
        let finalized = await transcriber.finalizeCount
        XCTAssertEqual(finalized, 1, "the existing finalize path runs")

        // The same frozen words never end a second turn.
        for _ in 0..<quietChunks { await pipeline.push(levelFrame(0)) }
        await pipeline.settle()
        let again = await pipeline.tail.types
        XCTAssertEqual(again.filter { $0 == "UserStoppedSpeakingFrame" }.count, 1)
    }

    func testFrozenPartialOverLoudAudioDoesNotEndTheTurn() async {
        let transcriber = FakeTranscriber(volatileReadings: ["find it."],
                                          confirmedResult: .success("find it."))
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        for _ in 0..<24 { await pipeline.push(levelFrame(0.1)) }
        await pipeline.settle()

        let types = await pipeline.tail.types
        XCTAssertFalse(types.contains("UserStoppedSpeakingFrame"),
                       "audio above the quiet level is not a silent tail")
    }

    func testNothingHeardOverQuietAudioDoesNotEndATurn() async {
        let transcriber = FakeTranscriber(confirmedResult: .success(""))
        await transcriber.setFinalizes(true)
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        for _ in 0..<24 { await pipeline.push(levelFrame(0)) }
        await pipeline.settle()

        let types = await pipeline.tail.types
        XCTAssertFalse(types.contains("UserStoppedSpeakingFrame"))
        let finalized = await transcriber.finalizeCount
        XCTAssertEqual(finalized, 0)
    }

    func testATurnEndWithNothingHeardIsNotFinalized() async {
        let transcriber = FakeTranscriber(confirmedResult: .success(""))
        await transcriber.setFinalizes(true)
        let pipeline = await ScriptedPipeline.make([ASRProcessor(transcriber: transcriber),
                                                    PassThroughProcessor()])

        await pipeline.push(levelFrame(0))
        await pipeline.push(UserStoppedSpeakingFrame(reason: .silence, silenceSeconds: 0.3))
        await pipeline.settle()

        let finalized = await transcriber.finalizeCount
        XCTAssertEqual(finalized, 0, "nothing was heard, so nothing is finalized")
        let transcripts = await pipeline.tail.frames.compactMap { $0 as? TranscriptionFrame }
        XCTAssertTrue(transcripts.isEmpty, "an empty turn is not a user turn")
    }
}

/// `ASRProcessor` owns "the person's turn is open" and the caption that follows it.
final class PersonTurnCaptionTests: XCTestCase {
    private actor Captions {
        var states: [ConversationState] = []
        func add(_ frame: any Frame) { if let state = frame as? StateFrame { states.append(state.state) } }
    }

    private func audio() -> AudioFrame {
        AudioFrame(audio: CapturedAudio(samples: [Float](repeating: 0.1, count: 1_600), sampleRate: 16_000))
    }

    func testPartialsShowOnlyWhileTheTurnIsOpen() async {
        let transcriber = FakeTranscriber(volatileReadings: ["what ch", "what ch", "what changed", "late"])
        let asr = ASRProcessor(transcriber: transcriber)
        let captions = Captions()
        let push = Push { frame, _ in await captions.add(frame) }

        _ = await asr.process(UserStartedSpeakingFrame(), push: push)
        for _ in 0..<3 { _ = await asr.process(audio(), push: push) }
        _ = await asr.process(UserStoppedSpeakingFrame(reason: .silence), push: push)
        _ = await asr.process(audio(), push: push)

        let states = await captions.states.filter { if case .hearing = $0 { return true }; return false }
        XCTAssertEqual(states, [.hearing(""), .hearing("what ch"), .hearing("what changed")])
    }

    func testABargeInOpensTheTurnAndAStopClosesIt() async {
        let transcriber = FakeTranscriber(volatileReadings: ["So I'm trying to", "half a sent"])
        let asr = ASRProcessor(transcriber: transcriber)
        let captions = Captions()
        let push = Push { frame, _ in await captions.add(frame) }

        // Speaking again after a pause barges in: the words show even if the VAD's start never arrives.
        await asr.interrupted(reason: .bargeIn, push: push)
        _ = await asr.process(audio(), push: push)
        await asr.interrupted(reason: .stopped, push: push)
        _ = await asr.process(audio(), push: push)

        let states = await captions.states
        XCTAssertTrue(states.contains(.hearing("So I'm trying to")), "got \(states)")
        XCTAssertFalse(states.contains(.hearing("half a sent")), "a Stop press closes the turn, got \(states)")
    }
}

