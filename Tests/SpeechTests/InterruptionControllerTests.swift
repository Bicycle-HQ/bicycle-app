import Testing
import Foundation
@testable import Base
@testable import Perceive
@testable import TestSupport

// Ports all NINE barge-in tests from `VoiceConversationTests` (behaviour-inventory rows 4–12; the plan's Q8
// says "8", the inventory's §2.3 corrects that to 9). The controller is tested in isolation with a two-node
// chain: `[InterruptionController, ScriptedTTS]`.

/// Converts a downstream trigger frame into an upstream TTS frame — the shape `SpeakerSink` (Q7) will have,
/// decoupled from Q7's specific choice to key `TTSStoppedFrame` off `LLMResponseEndFrame`.
private enum TTSControl: Frame {
    case start
    case stop
}

private actor ScriptedTTS: FrameProcessor {
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case TTSControl.start:
            await push(TTSStartedFrame(), .upstream)
            return .consumed
        case TTSControl.stop:
            await push(TTSStoppedFrame(), .upstream)
            return .consumed
        default:
            return .pass
        }
    }
}

@Suite("InterruptionController")
struct InterruptionControllerTests {

    /// Builds a two-node chain `[InterruptionController, ScriptedTTS]` and returns both, so a test can drive
    /// TTS start/stop independently of the `Event` vocabulary.
    fileprivate static func rig(
        gate: BargeInGate = BargeInGate()
    ) async -> (sp: ScriptedPipeline, controller: InterruptionController) {
        let controller = InterruptionController(gate: gate)
        let sp = await ScriptedPipeline.make(
            [controller, ScriptedTTS()],
            names: ["controller", "tts"]
        )
        return (sp, controller)
    }

    static func startTTS(_ sp: ScriptedPipeline) async {
        await sp.push(TTSControl.start)
    }

    static func stopTTS(_ sp: ScriptedPipeline) async {
        await sp.push(TTSControl.stop)
    }

    static func voiceActivity(_ sp: ScriptedPipeline, _ isAboveThreshold: Bool) async {
        await sp.push(VoiceActivityFrame(probability: isAboveThreshold ? 0.9 : 0.05, isAboveThreshold: isAboveThreshold))
    }

    static func partial(_ sp: ScriptedPipeline, _ text: String) async {
        await sp.push(InterimTranscriptionFrame(text: text))
    }

    // MARK: - Audio energy is not consent to interrupt

    @Test("three above-threshold chunks and no transcript do not cut the agent off")
    func aVadRunAloneIsNotBargeIn() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        for _ in 0..<BargeInGate.measuredRequiredRunChunks {
            await Self.voiceActivity(sp, true)
        }

        #expect(await sp.tail.interruptions == 0, "room audio must not silence the agent without decoded words")
        #expect(await sp.head.interruptions == 0)
    }

    @Test("VAD onset alone does not notify the app of a barge-in")
    func vadOnsetAloneDoesNotInvokeBargeInCallback() async throws {
        let (sp, controller) = await Self.rig()
        let callbacks = Counter()
        await controller.setOnBargeIn { callbacks.bump() }
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        await sp.push(UserStartedSpeakingFrame())
        await sp.settle()

        #expect(callbacks.value == 0)
    }

    @Test("the app is notified only after VAD and a meaningful transcript")
    func meaningfulTranscriptInvokesBargeInCallback() async throws {
        let (sp, controller) = await Self.rig()
        let callbacks = Counter()
        await controller.setOnBargeIn { callbacks.bump() }
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "hello")
        await sp.settle()
        #expect(callbacks.value == 0)

        await Self.partial(sp, "hello canvas")
        await sp.settle()
        #expect(callbacks.value == 1)
    }

    // MARK: - Row 6: the noise fixture's two-chunk run does not interrupt; a gap re-arms

    @Test("audio activity never interrupts, but a decoded partial still does")
    func aTwoChunkTransientDoesNotInterrupt() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, false)

        #expect(await sp.tail.interruptions == 0, "a cough must not cut the agent off mid-sentence")

        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, true)
        #expect(await sp.tail.interruptions == 0, "additional room audio must remain harmless")

        // Positive control: the same armed controller does act once ASR has produced actual words, so the
        // preceding absence is not vacuous.
        await Self.partial(sp, "please stop")
        #expect(await sp.tail.interruptions == 1,
                "a decoded partial is the required barge-in signal")
    }

    // MARK: - Row 7: fires after the turn has finished, while audio is still playing

    @Test("barge-in still fires after the turn has finished, while audio is still playing")
    func bargeInFiresWhileAudioOutlivesTheTurn() async throws {
        let (sp, controller) = await Self.rig()
        await Self.startTTS(sp)

        // The turn itself finishing (an `LLMResponseEndFrame` reaching some later node) is deliberately NOT
        // modelled here — this double keeps TTS armed until `TTSControl.stop` arrives, which is the whole
        // point: the turn is over, but the reply is still audible, and that window is most of a long reply.
        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "actually stop")

        #expect(await sp.tail.interruptions == 1)
        #expect(await controller.lastBargeInText == "actually stop")
    }

    // MARK: - Row 8: a partial with nothing playing is ordinary hearing, not barge-in

    /// Mutation note.
    @Test("a partial with nothing playing is ordinary hearing, not barge-in")
    func aPartialWithSilenceIsNotBargeIn() async throws {
        let (sp, controller) = await Self.rig()
        // No TTS active.

        await Self.partial(sp, "what changed")
        for _ in 0..<5 { await Self.voiceActivity(sp, true) }

        #expect(await sp.tail.interruptions == 0)
        // "display frame emitted": with nothing playing, the partial is ordinary hearing and must be
        // forwarded downstream, not swallowed.
        let tailTypes = await sp.types(at: 1)
        #expect(tailTypes.contains("InterimTranscriptionFrame"),
                "an unarmed controller must forward the partial for display, got \(tailTypes)")

        // The positive control: the SAME words, with the agent audible, are a barge-in.
        await Self.startTTS(sp)
        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "what changed")

        #expect(await sp.tail.interruptions == 1,
                "armed, the identical partial must fire — the difference is the TTS window, not an inert gate")
        #expect(await controller.lastBargeInText == "what changed")
    }

    // MARK: - The transcript is the only trigger

    @Test("acoustic activity alone does not arm an interruption; the partial does")
    func onlyTheDecodedPartialInterrupts() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        // Acoustic activity on its own leaves the reply alone.
        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, true)
        #expect(await sp.tail.interruptions == 0)

        // The decoded words are what fires it.
        await Self.partial(sp, "stop now")
        #expect(await sp.tail.interruptions == 1)
    }

    // MARK: - Empty partials do not interrupt

    @Test("an empty partial never interrupts even after a VAD run")
    func anEmptyPartialDoesNotDiscardTheCandidateWindow() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        for _ in 0..<BargeInGate.measuredRequiredRunChunks { await Self.voiceActivity(sp, true) }
        await Self.partial(sp, "")

        #expect(await sp.tail.interruptions == 0)
    }

    // MARK: - Row 12: a continuing run after a barge-in does not interrupt again

    @Test("a continuing run after a barge-in does not interrupt again")
    func bargeInFiresOncePerInterruption() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        // A real interruption lights the VAD before the ASR has words.
        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "stop now")
        #expect(await sp.tail.interruptions == 1)
        let epochsAfterFirst = await sp.epochs()

        for _ in 0..<6 { await Self.voiceActivity(sp, true) }
        #expect(await sp.tail.interruptions == 1,
                "the person is still mid-sentence; there is nothing left to stop")
        #expect(await sp.epochs() == epochsAfterFirst, "epoch +1, not +2")
    }

    // MARK: - Row 4: a partial while speaking is barge-in

    @Test("a partial while speaking is barge-in: playback stops and the turn is abandoned")
    func aPartialWhileSpeakingIsBargeIn() async throws {
        let (sp, controller) = await Self.rig()
        await Self.startTTS(sp)

        // A real interruption lights the VAD before the ASR has words.
        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "no wait")

        #expect(await sp.tail.interruptions == 1)
        #expect(await controller.lastBargeInText == "no wait")
    }

    // MARK: -: a partial the microphone never heard is not a barge-in

    @Test("a partial with the VAD silent throughout never interrupts")
    func aPartialWithNoVoiceActivityDoesNotInterrupt() async throws {
        let (sp, controller) = await Self.rig()
        await Self.startTTS(sp)

        // The shape of the log: a stale decoder tail re-reported on chunk after chunk the VAD scored at 0.000.
        for _ in 0..<3 {
            await Self.voiceActivity(sp, false)
            await Self.partial(sp, "ads")
        }

        #expect(await sp.tail.interruptions == 0,
                "nobody spoke; the text came from the recogniser's own leftovers")
        // Still forwarded for display — this node consumes nothing.
        let tailTypes = await sp.types(at: 1)
        #expect(tailTypes.contains("InterimTranscriptionFrame"),
                "an ignored partial must still reach the display, got \(tailTypes)")
    }

    @Test("a partial on the same chunk as voice activity interrupts")
    func aPartialWithLiveVoiceActivityInterrupts() async throws {
        let (sp, controller) = await Self.rig()
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        await Self.partial(sp, "no")

        #expect(await sp.tail.interruptions == 1)
        #expect(await controller.lastBargeInText == "no")
    }

    @Test("one silent chunk between the voice and the words still interrupts")
    func recencyWindowSurvivesOneQuietChunk() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, false)
        await Self.partial(sp, "no")

        #expect(await sp.tail.interruptions == 1,
                "the ASR is a chunk or two behind the VAD by construction")
    }

    @Test("three silent chunks after the voice close the window")
    func recencyWindowClosesAfterThreeQuietChunks() async throws {
        let (sp, _) = await Self.rig()
        await Self.startTTS(sp)

        await Self.voiceActivity(sp, true)
        for _ in 0..<3 { await Self.voiceActivity(sp, false) }
        await Self.partial(sp, "no")

        #expect(await sp.tail.interruptions == 0,
                "whatever the recogniser decoded there, the microphone heard nothing")
    }

    @Test("a voice heard just before the reply's start reached this node still counts for its words")
    func voiceCurrentAtArmingCounts() async throws {
        let (sp, _) = await Self.rig()
        // The start travels up from the speaker, the activity down from the capture: the person's voice can
        // arrive first (web, cue stage on).
        await Self.voiceActivity(sp, true)
        await Self.startTTS(sp)
        await Self.partial(sp, "wait stop that")

        #expect(await sp.tail.interruptions == 1, "the reply had made no sound; that voice was the person's")
    }

    @Test("a voice that stopped before the reply started does not count for later words")
    func voiceEndedBeforeArmingIsForgotten() async throws {
        let (sp, _) = await Self.rig()
        await Self.voiceActivity(sp, true)
        await Self.voiceActivity(sp, false)
        await Self.startTTS(sp)
        await Self.partial(sp, "wait stop that")

        #expect(await sp.tail.interruptions == 0, "activity from before the reply is forgotten at arming")
    }

}

// MARK: - Something outside the pipeline has to hear the barge-in

/// A counter a `@Sendable` closure can bump from whatever executor the controller's push happens to run on.
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func bump() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

@Suite("InterruptionController barge-in observer")
struct InterruptionControllerObserverTests {

    @Test("a barge-in calls onBargeIn once, after the StartInterruptionFrame is raised")
    func bargeInCallsTheObserver() async throws {
        let (sp, controller) = await InterruptionControllerTests.rig()
        let calls = Counter()
        await controller.setOnBargeIn { calls.bump() }
        await InterruptionControllerTests.startTTS(sp)

        await InterruptionControllerTests.voiceActivity(sp, true)
        await InterruptionControllerTests.partial(sp, "wait why")

        #expect(await sp.tail.interruptions == 1, "the interruption is still raised to the pipeline")
        #expect(calls.value == 1, "the observer hears exactly one barge-in")
    }

    @Test("room audio alone never calls onBargeIn")
    func audioAloneDoesNotCallTheObserver() async throws {
        let (sp, controller) = await InterruptionControllerTests.rig()
        let calls = Counter()
        await controller.setOnBargeIn { calls.bump() }
        await InterruptionControllerTests.startTTS(sp)

        for _ in 0..<6 { await InterruptionControllerTests.voiceActivity(sp, true) }

        #expect(calls.value == 0, "nothing was decoded, so nothing was cut")
    }
}

// MARK: - Announcements are interruptible

/// Announcements, result lines and loop narration reach the speech queue from outside the pipeline, so no
/// `TTSStartedFrame` arms the controller for them.
@Suite("InterruptionController during an announcement")
struct InterruptionControllerAnnouncementTests {

    @Test("a partial while the queue plays an announcement is a barge-in")
    func partialDuringAnnouncementInterrupts() async throws {
        let (sp, controller) = await InterruptionControllerTests.rig()
        let calls = Counter()
        await controller.setOnBargeIn { calls.bump() }
        await controller.setSpeechPlaying { true }

        await InterruptionControllerTests.voiceActivity(sp, true)
        await InterruptionControllerTests.partial(sp, "wait stop")

        #expect(await sp.tail.interruptions == 1, "the announcement is stopped through the same path")
        #expect(calls.value == 1)
    }

    @Test("nothing on the queue: a partial is ordinary hearing")
    func partialWithQuietQueueDoesNotInterrupt() async throws {
        let (sp, controller) = await InterruptionControllerTests.rig()
        await controller.setSpeechPlaying { false }

        await InterruptionControllerTests.voiceActivity(sp, true)
        await InterruptionControllerTests.partial(sp, "wait stop")

        #expect(await sp.tail.interruptions == 0)
    }
}

@Suite("InterruptionController stops fast")
struct InterruptionControllerSilenceTests {

    /// A box the silence hook writes the tail's interruption count into.
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        func add(_ value: Int) { lock.lock(); values.append(value); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return values }
    }

    @Test("the silence hook runs once, before the interruption travels the pipeline")
    func silenceRunsBeforeTheReset() async throws {
        let (sp, controller) = await InterruptionControllerTests.rig()
        let silences = Counter()
        let bargeIns = Counter()
        let seenAtSilence = Seen()
        await controller.setOnSilence {
            silences.bump()
            seenAtSilence.add(bargeIns.value)
        }
        await controller.setOnBargeIn { bargeIns.bump() }
        await InterruptionControllerTests.startTTS(sp)

        await InterruptionControllerTests.voiceActivity(sp, true)
        await InterruptionControllerTests.partial(sp, "wait stop")

        #expect(silences.value == 1)
        #expect(seenAtSilence.all == [0], "silence comes before the reset and its observer")
        #expect(await sp.tail.interruptions == 1)
    }
}
