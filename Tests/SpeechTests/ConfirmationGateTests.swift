import Testing
import Foundation
@testable import Base
@testable import Runtime
@testable import KnowledgeBase
@testable import Perceive
@testable import Decide
@testable import Stage
@testable import Work
@testable import TestSupport

// Q10 — `ConfirmationGate` and `DispatchSink`.

private enum TTSControl: Frame {
    case start
    case stop
    /// The speaker finished playing the last owned question it was handed.
    case played
}

/// Converts a downstream trigger into the upstream TTS frames `InterruptionController` needs to arm/disarm —
/// mirrors `InterruptionControllerTests.ScriptedTTS` exactly (that one is file-private there, so this file
/// needs its own copy).
private actor ScriptedTTS: FrameProcessor {
    /// The last owned question handed to this speaker, so `.played` can report it against the owner the gate
    /// is waiting for.
    private var lastOwnedQuestion: TTSTextFrame?

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case let question as TTSTextFrame where question.owner != nil:
            lastOwnedQuestion = question
            return .pass
        case TTSControl.start:
            await push(TTSStartedFrame(), .upstream)
            return .consumed
        case TTSControl.stop:
            await push(TTSStoppedFrame(), .upstream)
            return .consumed
        case TTSControl.played:
            guard let question = lastOwnedQuestion else { return .consumed }
            // The whole reply was 179 frames, and the question FluidAudio split in two.
            let tag = UtteranceTag(id: 4, owner: question.owner, text: question.chunk.text)
            await push(UtterancePlayedFrame(playback: UtterancePlayback(
                tag: tag, outcome: .complete, framesGenerated: 179, framesPlayed: 179,
                chunksStarted: 2, chunkCount: 2)), .upstream)
            return .consumed
        default:
            return .pass
        }
    }
}

/// Records every `(brief, reply)` pair it was asked to classify and returns a scripted decision.
private actor FakeClassifier: ConfirmationClassifying {
    private var decision: ConfirmationDecision
    private var errorToThrow: Error?
    private(set) var calls: [(brief: String, reply: String)] = []

    init(decision: ConfirmationDecision = .cancel, errorToThrow: Error? = nil) {
        self.decision = decision
        self.errorToThrow = errorToThrow
    }

    func classify(brief: String, reply: String) async throws -> ConfirmationDecision {
        calls.append((brief, reply))
        if let errorToThrow { throw errorToThrow }
        return decision
    }
}

/// The consent twin of `FakeClassifier`: a reply to a consent question is read by a model, never keyword-matched.
private actor FakeConsentClassifier: PermissionClassifying {
    private let reading: PermissionReplyReading
    /// Read in order, one per reply, before `reading`.
    private var readings: [PermissionReplyReading]
    private let errorToThrow: Error?
    private(set) var calls: [(question: String, reply: String)] = []

    init(reading: PermissionReplyReading = .answer(.deny), readings: [PermissionReplyReading] = [],
         errorToThrow: Error? = nil) {
        self.reading = reading
        self.readings = readings
        self.errorToThrow = errorToThrow
    }

    func classify(question: String, reply: String) async throws -> PermissionReplyReading {
        calls.append((question, reply))
        if let errorToThrow { throw errorToThrow }
        return readings.isEmpty ? reading : readings.removeFirst()
    }
}

/// A clock a test moves by hand.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_000)
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current += seconds; lock.unlock() }
}

/// Collects what the gate handed the consent coordinator, from outside the pipeline actor, and answers with `action`.
private final class ConsentReplyBox: @unchecked Sendable {
    struct Entry: Sendable {
        let consentID: String
        let outcome: ConsentVoiceOutcome
    }
    private let lock = NSLock()
    private var _all: [Entry] = []
    let action: ConsentReplyAction
    /// The coordinator's own answer: an unrelated reply is handed on as a turn, anything else closes the question.
    let asCoordinator: Bool
    init(action: ConsentReplyAction = .close, asCoordinator: Bool = false) {
        self.action = action
        self.asCoordinator = asCoordinator
    }
    func note(_ consentID: String, _ outcome: ConsentVoiceOutcome) -> ConsentReplyAction {
        lock.lock(); _all.append(Entry(consentID: consentID, outcome: outcome)); lock.unlock()
        if asCoordinator, case .unrelated = outcome { return .handOnTurn }
        return asCoordinator ? .close : action
    }
    var all: [Entry] { lock.lock(); defer { lock.unlock() }; return _all }
}

/// The native window is a UI concern, but the gate owns the decision it releases.
private final class ConfirmationTimeoutWindowBox: @unchecked Sendable {
    typealias Reply = @Sendable (ConfirmationDecision) async -> Void

    private let lock = NSLock()
    private var _prompts: [ConfirmationPrompt] = []
    private var reply: Reply?

    var prompts: [ConfirmationPrompt] {
        lock.lock(); defer { lock.unlock() }
        return _prompts
    }

    func present(_ prompt: ConfirmationPrompt, reply: @escaping Reply) {
        lock.lock()
        _prompts.append(prompt)
        self.reply = reply
        lock.unlock()
    }

    func answer(_ decision: ConfirmationDecision) async {
        // `withLock` rather than a bare lock/unlock pair: this method is async, and Swift 6 makes the
        // unscoped calls unavailable from an async context because a suspension between them would hold the
        // lock across an await.
        let reply: Reply? = lock.withLock {
            let taken = self.reply
            self.reply = nil
            return taken
        }
        await reply?(decision)
    }
}

/// This remains a lock-based test double because the test reads its recorded briefs from outside the pipeline actor.
private final class FakeDispatcher: VoiceDispatching, @unchecked Sendable {
    private let lock = NSLock()
    private var _briefs: [String] = []
    private var _confirmed: [ConfirmedBrief] = []
    var errorToThrow: Error?

    var briefs: [String] {
        lock.lock(); defer { lock.unlock() }
        return _briefs
    }

    var confirmed: [ConfirmedBrief] {
        lock.lock(); defer { lock.unlock() }
        return _confirmed
    }

    func dispatch(_ confirmed: ConfirmedBrief) async throws {
        try record(confirmed)
    }

    private func record(_ confirmed: ConfirmedBrief) throws {
        lock.lock(); defer { lock.unlock() }
        if let errorToThrow { throw errorToThrow }
        _briefs.append(confirmed.brief)
        _confirmed.append(confirmed)
    }
}

private struct StubError: Error, LocalizedError {
    var errorDescription: String? { "stub failure" }
}

/// A `sleep` the test releases by hand.
private final class SleepLatch: @unchecked Sendable {
    private let lock = NSLock()
    private var released = false
    private var sleepers: [CheckedContinuation<Void, Never>] = []

    var sleep: @Sendable (TimeInterval) async -> Void {
        { [self] _ in
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                lock.lock()
                if released { lock.unlock(); wake.resume(); return }
                sleepers.append(wake)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        released = true
        let due = sleepers
        sleepers.removeAll()
        lock.unlock()
        for wake in due { wake.resume() }
    }
}

/// A clock the test moves by hand.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var sleepers: [(deadline: TimeInterval, wake: CheckedContinuation<Void, Never>)] = []
    private var asked: [TimeInterval] = []

    var sleep: @Sendable (TimeInterval) async -> Void {
        { [self] seconds in
            await withCheckedContinuation { (wake: CheckedContinuation<Void, Never>) in
                lock.lock()
                asked.append(seconds)
                sleepers.append((now + seconds, wake))
                lock.unlock()
            }
        }
    }

    var requested: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return asked }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        now += seconds
        let due = sleepers.filter { $0.deadline <= now }
        sleepers.removeAll { $0.deadline <= now }
        lock.unlock()
        for sleeper in due { sleeper.wake.resume() }
    }
}

@Suite("ConfirmationGate + DispatchSink")
struct ConfirmationGateTests {

    /// A `sleep` that suspends forever — used whenever a test needs the timeout to definitively NOT fire
    /// during its own lifetime, without relying on a wall-clock margin.
    private static let neverSleep: @Sendable (TimeInterval) async -> Void = { _ in
        await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
    }

    /// A `sleep` that returns immediately — used only by the dedicated timeout test, where firing promptly IS
    /// the thing under test.
    private static let immediateSleep: @Sendable (TimeInterval) async -> Void = { _ in }

    private static func rig(
        decision: ConfirmationDecision = .cancel,
        classifierError: Error? = nil,
        dispatcherError: Error? = nil,
        policy: DispatchPolicy = .confirmEverything,
        timeoutSeconds: TimeInterval = 0,
        traces: GateTraceBox = GateTraceBox(),
        onConfirmationTimeout: (@Sendable (ConfirmationPrompt,
                                           @escaping @Sendable (ConfirmationDecision) async -> Void) async -> Void)? = nil,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = neverSleep
    ) async -> (
        sp: ScriptedPipeline,
        controller: InterruptionController,
        classifier: FakeClassifier,
        dispatcher: FakeDispatcher
    ) {
        let controller = InterruptionController()
        let classifier = FakeClassifier(decision: decision, errorToThrow: classifierError)
        let dispatcher = FakeDispatcher()
        dispatcher.errorToThrow = dispatcherError
        let gate = ConfirmationGate(
            classifier: classifier,
            policy: policy,
            timeoutSeconds: timeoutSeconds,
            onConfirmationTimeout: onConfirmationTimeout,
            trace: { traces.note($0) },
            sleep: sleep
        )
        let sink = DispatchSink(dispatcher: dispatcher)
        let sp = await ScriptedPipeline.make(
            [controller, gate, sink, ScriptedTTS()],
            names: ["controller", "gate", "sink", "tts"]
        )
        return (sp, controller, classifier, dispatcher)
    }

    private static func open(
        _ sp: ScriptedPipeline,
        brief: String = "add a retry to the upload path",
        understood: String = ""
    ) async {
        var input = ["brief": brief]
        if !understood.isEmpty { input["understood"] = understood }
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: input))
    }

    /// A reply is a person SPEAKING, which is two frames on the wire and not one: `VADProcessor` pushes
    /// `UserStoppedSpeakingFrame` when the turn ends and `ASRProcessor` pushes the transcript behind it.
    private static func reply(_ sp: ScriptedPipeline, _ text: String) async {
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(TranscriptionFrame(text: text))
    }

    private static func outcomes(_ frames: [any Frame]) -> [TurnOutcome] {
        frames.compactMap { ($0 as? OutcomeFrame)?.outcome }
    }

    private static func dispatchFrames(_ frames: [any Frame]) -> [DispatchFrame] {
        frames.compactMap { $0 as? DispatchFrame }
    }

    /// Polls tap `index` for a frame matching `match`, rather than trusting `settle`'s count-stability
    /// heuristic alone — see the file header.
    @discardableResult
    private static func waitForFrame(
        _ sp: ScriptedPipeline, at index: Int, _ match: @escaping (any Frame) -> Bool
    ) async -> Bool {
        await waitUntil(3) {
            await sp.frames(at: index).contains(where: match)
        }
    }

    /// Polls a plain condition — used for the fake doubles' own synchronous, lock-protected state
    /// (`FakeDispatcher.briefs`) and for an actor's `async` state (`FakeClassifier.calls`) alike.
    @discardableResult
    private static func waitFor(_ condition: @escaping @Sendable () async -> Bool) async -> Bool {
        await waitUntil(3, condition)
    }

    // MARK: - The turn's own words are not its answer

    /// `UserContextAggregator` forwards every `TranscriptionFrame` downstream (its own doc comment names this
    /// gate as the reason), and `LLMProcessor` holds that frame in its queue for the whole time it is
    /// streaming the reply the tool call arrives in.
    @Test("the utterance that produced the tool call is never read as its answer")
    func theTurnsOwnWordsAreNotTheReply() async {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "create a demo python api")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        // No `UserStoppedSpeakingFrame` first: nobody has spoken since the question.
        await sp.push(TranscriptionFrame(text: "can you create a demo python api"))
        await sp.settle()

        #expect(await classifier.calls.isEmpty,
                "a request cannot be its own confirmation")
        #expect(dispatcher.briefs.isEmpty,
                "the whole point of the gate is that this brief has not gone anywhere yet")

        // And the question is still open, so a real answer still lands.
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.briefs == ["create a demo python api"] }
        #expect(dispatcher.briefs == ["create a demo python api"])
    }

    /// The same rule on the consent lane, for the same reason: a person who has not spoken since the question
    /// was put has not answered it.
    @Test("a consent question is not answered by words spoken before it was asked")
    func staleWordsDoNotAnswerAConsentQuestion() async {
        let (sp, answers, classifier) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-stale")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        await sp.push(TranscriptionFrame(text: "and then add a readme"))
        await sp.settle()
        #expect(await classifier.calls.isEmpty)
        #expect(answers.all.isEmpty, "an agent must not be answered by something said before it asked")

        await Self.reply(sp, "yes allow it")
        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .answered(.allow))
    }

    // MARK: - A click is a turn

    /// The mirror image of `theTurnsOwnWordsAreNotTheReply`, and the reason `heardSinceAsking` must NOT guard
    /// a `UserTurnFrame`.
    @Test("a click answers an open question, with nobody having spoken since it was asked")
    func aClickAnswersAnOpenQuestion() async {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        // No `UserStoppedSpeakingFrame` — a click is not speech.
        await sp.push(UserTurnFrame(text: "yes, go ahead", context: nil, source: .typed))

        await Self.waitFor { dispatcher.briefs == ["add a retry to the upload path"] }
        #expect(dispatcher.briefs == ["add a retry to the upload path"])
        #expect(await classifier.calls.map(\.reply) == ["yes, go ahead"],
                "the click's words are what the gate classified")
    }

    /// Consumed, not forwarded — for the same reason a spoken reply is: this gate is the only reader of a
    /// reply while it holds a question, and letting it through would start a second LLM turn on top of the
    /// pending one.
    @Test("a click that answers a question is consumed, not passed downstream")
    func aClickAnsweringAQuestionIsConsumed() async {
        let (sp, _, _, _) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        await sp.push(UserTurnFrame(text: "yes, go ahead", context: nil, source: .typed))
        await sp.settle()

        let downstream = await sp.types(at: 2)
        #expect(!downstream.contains("UserTurnFrame"),
                "the gate holds the reply; nothing downstream sees it")
    }

    /// The exception the guard has to keep, and the reason `UserTurnFrame` carries `spoken` at all.
    @Test("a spoken turn arriving behind its own tool call is not read as the answer")
    func aSpokenTurnsOwnWordsAreNotTheReply() async {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "create a demo python api")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        // No `UserStoppedSpeakingFrame` first: these are the turn's own words, held by `LLMProcessor` while
        // it streamed the tool call.
        await sp.push(UserTurnFrame(text: "can you create a demo python api", context: "the block",
                                    originIslandID: "answer-1", originBlockID: "s2", source: .speech))
        await sp.settle()

        #expect(await classifier.calls.isEmpty, "a request cannot be its own confirmation")
        #expect(dispatcher.briefs.isEmpty)

        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.briefs == ["create a demo python api"] }
        #expect(dispatcher.briefs == ["create a demo python api"])
    }

    /// And with no question open the gate is not in the click's way at all — the ordinary path, where the
    /// aggregator's `LLMRequestFrame` is what answers.
    @Test("a click with no question pending passes straight through the gate")
    func aClickWithNothingPendingPassesThrough() async {
        let (sp, _, classifier, _) = await Self.rig(decision: .confirm)

        await sp.push(UserTurnFrame(text: "Why Forking the parent?", context: "some document", source: .typed))
        await sp.settle()

        #expect(await classifier.calls.isEmpty, "there was no question to classify against")
        let downstream = await sp.types(at: 2)
        #expect(downstream.contains("UserTurnFrame"))
    }

    // MARK: - Confirm

    @Test("confirm dispatches the same brief, unchanged")
    func confirmDispatchesTheSameBrief() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.reply(sp, "yes, go ahead")

        await Self.waitFor { dispatcher.briefs == ["add a retry to the upload path"] }
        #expect(dispatcher.briefs == ["add a retry to the upload path"])

        await Self.waitForFrame(sp, at: 2) { ($0 as? DispatchFrame)?.brief == "add a retry to the upload path" }
        let sinkFrames = await sp.frames(at: 2)
        #expect(Self.dispatchFrames(sinkFrames).map(\.brief) == ["add a retry to the upload path"])

        let calls = await classifier.calls
        #expect(calls.count == 1)
        if let first = calls.first {
            #expect(first.brief == "add a retry to the upload path")
            #expect(first.reply == "yes, go ahead")
        }
    }

    // MARK: - Amend

    @Test("amend dispatches the revised brief, not the original")
    func amendDispatchesTheRevisedBrief() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(
            decision: .amend(brief: "add oauth, skip email auth")
        )

        await Self.open(sp, brief: "add oauth and email auth")
        await Self.reply(sp, "just drop oauth, keep email auth")

        await Self.waitFor { !dispatcher.briefs.isEmpty }
        #expect(dispatcher.briefs == ["add oauth, skip email auth"])
        #expect(dispatcher.briefs != ["add oauth and email auth"])
    }

    // MARK: - Cancel

    @Test("cancel dispatches nothing and reports .abandoned")
    func cancelDispatchesNothing() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel)

        await Self.open(sp)
        await Self.reply(sp, "no, forget it")

        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        #expect(dispatcher.briefs.isEmpty)
        let sinkFrames = await sp.frames(at: 2)
        #expect(Self.dispatchFrames(sinkFrames).isEmpty)
        #expect(Self.outcomes(sinkFrames).contains(where: { $0.isAbandoned }))
    }

    // MARK: - Timeout / silence

    @Test("silence times out: nothing is dispatched, and the turn still resolves")
    func timeoutDispatchesNothing() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(sleep: Self.immediateSleep)

        await Self.open(sp)
        // No reply at all — the timeout (0s, immediate sleep) is the only thing that can resolve this turn.
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        #expect(dispatcher.briefs.isEmpty)
        let sinkFrames = await sp.frames(at: 2)
        #expect(Self.dispatchFrames(sinkFrames).isEmpty)
        #expect(Self.outcomes(sinkFrames).contains(where: { $0.isAbandoned }),
                "a turn that opened must still reach exactly one terminal outcome (I3)")
    }

    // MARK: - The clock measures the person's time to answer

    /// The question the gate composes for them is about 180 characters — 11.7 s of PocketTTS speech — and it
    /// played behind a 5.6 s model sentence: 17.5 s of audio against an 8 s window.
    private static let v49Brief = "Check GitLab to confirm whether PR #22 is merged or still open."
    private static let v49Understood = "You want me to verify PR number 22's merge status by checking GitLab."

    /// The 8 s clock started when the question was composed, "Shall I go ahead? Say yes go ahead, or no
    /// stop." would have begun 14.8 s later, and the clock's own expiry cancelled the audio 6.8 s before
    /// that.
    @Test("a question longer than the window is still answerable: the clock starts when the question has been spoken")
    func theClockStartsWhenTheQuestionHasBeenSpoken() async throws {
        let traces = GateTraceBox()
        let clock = ManualClock()
        let (sp, _, _, dispatcher) = await Self.rig(
            decision: .confirm, timeoutSeconds: 8, traces: traces, sleep: clock.sleep
        )

        await Self.open(sp, brief: Self.v49Brief, understood: Self.v49Understood)
        await Self.waitForFrame(sp, at: 3) { ($0 as? TTSTextFrame)?.owner != nil }
        await Self.waitFor { !clock.requested.isEmpty }

        // Eight seconds pass while the audio is still playing.
        clock.advance(by: 8)
        await sp.settle()
        // At 17.5 s the speaker reports the question played to the end.
        clock.advance(by: 9.5)
        await sp.push(TTSControl.played)
        await Self.waitFor { traces.lines.contains { $0.hasPrefix("gate: question #4 played to completion") } }

        // Only now does the person answer.
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { !dispatcher.briefs.isEmpty }

        #expect(dispatcher.briefs == [Self.v49Brief],
                "an answer given after the question was heard must be accepted: \(traces.lines)")
        #expect(!Self.outcomes(await sp.frames(at: 2)).contains(where: { $0.isAbandoned }),
                "the clock must not run out while the question is still being spoken")
        #expect(traces.lines.contains {
            $0.hasPrefix("gate: question #4 played to completion (179/179 frames) — answer clock started, 8.0 s")
        }, "the log says when the clock started and why: \(traces.lines)")
    }

    /// Eight seconds of silence after the person has heard it still abandons, as before.
    @Test("the clock still runs out — eight seconds after the question was heard, not after it was composed")
    func theClockRunsOutFromTheEndOfTheQuestion() async {
        let traces = GateTraceBox()
        let clock = ManualClock()
        let (sp, _, _, dispatcher) = await Self.rig(timeoutSeconds: 8, traces: traces, sleep: clock.sleep)

        await Self.open(sp, brief: Self.v49Brief, understood: Self.v49Understood)
        await Self.waitForFrame(sp, at: 3) { ($0 as? TTSTextFrame)?.owner != nil }
        await Self.waitFor { !clock.requested.isEmpty }

        clock.advance(by: 17.5)
        await sp.settle()
        #expect(!Self.outcomes(await sp.frames(at: 2)).contains(where: { $0.isAbandoned }),
                "17.5 s of speech is not 17.5 s of silence")

        await sp.push(TTSControl.played)
        await Self.waitFor { clock.requested.count >= 2 }
        #expect(clock.requested.last == 8, "the answer clock is the configured eight seconds: \(clock.requested)")

        clock.advance(by: 7.9)
        await sp.settle()
        #expect(!Self.outcomes(await sp.frames(at: 2)).contains(where: { $0.isAbandoned }))

        clock.advance(by: 0.1)
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }
        #expect(dispatcher.briefs.isEmpty)
        #expect(traces.lines.contains { $0.hasPrefix("gate: timed out after 8.0 s, 0 unheard replies — abandoned") },
                "\(traces.lines)")
    }

    @Test("twelve seconds of silence after a completed confirmation opens a window that can resolve it")
    func silenceAfterAHeardQuestionOpensAConfirmationWindow() async {
        let clock = ManualClock()
        let window = ConfirmationTimeoutWindowBox()
        let (sp, _, _, dispatcher) = await Self.rig(
            timeoutSeconds: 12,
            onConfirmationTimeout: { prompt, reply in window.present(prompt, reply: reply) },
            sleep: clock.sleep
        )

        await Self.open(sp, brief: "merge the retry PR", understood: "You want the retry PR merged.")
        await Self.waitForFrame(sp, at: 3) { ($0 as? TTSTextFrame)?.owner != nil }
        await sp.push(TTSControl.played)
        await Self.waitFor { clock.requested.count >= 2 }
        #expect(clock.requested.last == 12)

        clock.advance(by: 12)
        await Self.waitFor { window.prompts.count == 1 }
        #expect(window.prompts == [ConfirmationPrompt(
            brief: "merge the retry PR", understood: "You want the retry PR merged."
        )])
        #expect(!Self.outcomes(await sp.frames(at: 2)).contains(where: { $0.isAbandoned }),
                "the request stays pending until the window is answered")

        await window.answer(.confirm)
        await Self.waitFor { dispatcher.briefs == ["merge the retry PR"] }
        #expect(dispatcher.briefs == ["merge the retry PR"])
    }

    /// The gate cannot hang on a report that never comes — a player that does not attribute frames, a session
    /// nothing closes.
    @Test("a question whose playback is never reported is still bounded: the ceiling starts the answer clock")
    func theCeilingBoundsAQuestionNobodyReportsPlayed() async {
        let traces = GateTraceBox()
        let clock = ManualClock()
        let (sp, _, _, dispatcher) = await Self.rig(timeoutSeconds: 8, traces: traces, sleep: clock.sleep)

        await Self.open(sp, brief: Self.v49Brief, understood: Self.v49Understood)
        await Self.waitFor { !clock.requested.isEmpty }
        #expect(clock.requested.first == 60, "the first thing asked of the clock is the ceiling, not the answer window: \(clock.requested)")

        clock.advance(by: 60)
        await Self.waitFor { clock.requested.count >= 2 }
        #expect(traces.lines.contains {
            $0.hasPrefix("gate: question playback not reported after 60.0 s — answer clock started anyway, 8.0 s")
        }, "\(traces.lines)")
        #expect(!Self.outcomes(await sp.frames(at: 2)).contains(where: { $0.isAbandoned }), "the ceiling starts the clock; it does not abandon")

        clock.advance(by: 8)
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }
        #expect(dispatcher.briefs.isEmpty)
    }

    // MARK: - What the log says about a question nobody answered

    /// The gate asked "Shall I go ahead?", VAD reported a person speaking at +30.3 s, the recogniser returned
    /// an empty final at +31.2 s, and at +36.0 s the confirmation clock ran out with
    /// `OutcomeFrame(abandoned)`.
    @Test("run 36: an unheard reply and the clock running out are both on the log, and the timeout counts them")
    func theUnheardReplyAndTheTimeoutReachTheLog() async {
        let traces = GateTraceBox()
        let latch = SleepLatch()
        let (sp, _, _, dispatcher) = await Self.rig(
            timeoutSeconds: 8, traces: traces, sleep: latch.sleep
        )

        await Self.open(sp, brief: "merge the retry PR")
        await Self.waitForFrame(sp, at: 3) { ($0 as? TTSTextFrame)?.owner != nil }
        // The question is heard to the end; the answer clock starts here, and the person answers into it.
        await sp.push(TTSControl.played)
        await Self.waitFor { traces.lines.contains { $0.hasPrefix("gate: question #4 played to completion") } }

        // Exactly what run 36 produced: VAD heard a person, the recogniser decoded nothing, and
        // `ASRProcessor` pushed this pair instead of a `TranscriptionFrame` (plan §3.4b).
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(StateFrame(state: .listening))
        await sp.settle()

        // Only now does the clock run out — the empty reply landed inside it, which is the ordering the whole
        // failure is about.
        latch.release()
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        #expect(traces.lines.contains("gate: open kind=dispatch(lookup claude) timeout=8.0 s brief=merge the retry PR"),
                "the box opening says what it is holding and how long for: \(traces.lines)")
        #expect(traces.lines.contains { $0.hasPrefix("gate: asked \"Shall I go ahead?") },
                "the question that was spoken is on the log: \(traces.lines)")
        #expect(traces.lines.contains { $0.hasPrefix("gate: question #4 played to completion (179/179 frames) — answer clock started, 8.0 s") },
                "the log says the clock started when the question had been heard: \(traces.lines)")
        #expect(traces.lines.contains {
            $0.hasPrefix("gate: reply unheard — empty transcript, clock at")
                && $0.hasSuffix(" of 8.0 s")
        }, "an unheard reply is a fact about the run, not an absence: \(traces.lines)")
        #expect(traces.lines.contains { $0.hasPrefix("gate: timed out after 8.0 s, 1 unheard reply") },
                "the timeout names how many replies went unheard before it: \(traces.lines)")
        #expect(dispatcher.briefs.isEmpty)
    }

    /// They answered, the recogniser decoded nothing, the gate said nothing, and eight seconds later the work
    /// was dropped in silence.
    @Test("a confirmation dropped on an unheard reply says so aloud; plain silence stays silent")
    func aDroppedConfirmationIsSaidAloud() async {
        let latch = SleepLatch()
        let (sp, _, _, _) = await Self.rig(timeoutSeconds: 8, sleep: latch.sleep)

        await Self.open(sp, brief: "merge the retry PR")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.settle()
        latch.release()
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        let frames = await sp.frames(at: 2)
        #expect(Self.spoken(frames).contains(ConfirmationGate.unheardTimeoutSentence),
                "an answer nobody could hear is not a reason to drop the work in silence")
        let said = frames.firstIndex { ($0 as? TTSTextFrame)?.chunk.text == ConfirmationGate.unheardTimeoutSentence }
        let dropped = frames.firstIndex { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }
        #expect(said != nil && dropped != nil && said! < dropped!,
                "it is said before the turn ends, not after it")
    }

    @Test("silence with nothing unheard behind it times out without a word, exactly as before")
    func plainSilenceTimesOutSilently() async {
        let (sp, _, _, _) = await Self.rig(sleep: Self.immediateSleep)

        await Self.open(sp)
        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        #expect(Self.spoken(await sp.frames(at: 2)).contains(ConfirmationGate.unheardTimeoutSentence) == false,
                "nobody said anything, so there is nothing to say we missed")
    }

    @Test("a confirmed brief traces the reply it was read from and the lane it left on")
    func aConfirmTracesTheReplyAndTheRelease() async {
        let traces = GateTraceBox()
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm, traces: traces)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.briefs == ["add a retry to the upload path"] }

        #expect(traces.lines.contains("gate: reply \"yes go ahead\" → confirm"),
                "what the classifier made of the reply is the missing half of every gate exchange: \(traces.lines)")
        #expect(traces.lines.contains("gate: released kind=dispatch(lookup claude)"),
                "the release closes the exchange a grep for `gate:` reads: \(traces.lines)")
    }

    // MARK: - Interruption while pending

    @Test("an interruption while pending drops the brief, even if a confirm arrives afterwards")
    func interruptionDropsThePendingBrief() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await sp.run(.interrupt)
        await Self.reply(sp, "yes, go ahead")
        await sp.settle()

        #expect(dispatcher.briefs.isEmpty,
                "the epoch discards the held brief; a same-text confirm after the interrupt must not dispatch")
        let sinkFrames = await sp.frames(at: 2)
        #expect(Self.dispatchFrames(sinkFrames).isEmpty)
    }

    // MARK: - Empty transcription (the measured problem)

    @Test("an empty ASR reply is treated as unheard: pending survives and a later real reply still resolves it")
    func emptyTranscriptionIsTreatedAsUnheard() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")

        // What `ASRProcessor` (Q5) actually produces for a whitespace-only confirmed transcript — no
        // `TranscriptionFrame` at all, just this pair (plan §3.4b).
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(StateFrame(state: .listening))
        await sp.settle()

        // Not treated as cancel-by-silence:
        let midFrames = await sp.frames(at: 2)
        #expect(Self.outcomes(midFrames).contains(where: { $0.isAbandoned }) == false,
                "an empty reply must not resolve the confirmation as abandoned")
        #expect(midFrames.contains { $0 is StateFrame } == false,
                "the empty-ASR StateFrame(.listening) must not leak through while still pending")
        #expect(dispatcher.briefs.isEmpty)

        // Not hung forever either — a real reply still resolves it:
        await Self.reply(sp, "yes, go ahead")
        await Self.waitFor { dispatcher.briefs == ["add a retry to the upload path"] }

        #expect(dispatcher.briefs == ["add a retry to the upload path"])
        let calls = await classifier.calls
        #expect(calls.count == 1, "the empty reply must not itself have reached the classifier")
    }

    // MARK: - Barge-in gate override
    // `gateOverrideRelaxesWhilePendingAndRestoresAfter` lived here and was red on every run since `399ce5a`.
    // So `interruptions` stayed 0 and all three assertions failed — nothing to do with the `VADProcessor`
    // race blamed, which had already been fixed by the `turnToken` resume guard.

    // MARK: - Invariant I7: nothing reaches the sink without a same-epoch DispatchFrame

    @Test("I7: DispatchSink never dispatches without a DispatchFrame from ConfirmationGate in the current epoch")
    func i7NothingReachesTheSinkWithoutADispatchFrame() async throws {
        // Cancel, timeout, and an interruption while pending are exactly the three "no DispatchFrame" paths
        // pinned above; this test adds the direct check that DISPATCHSINK ITSELF never acts without one —
        // sending every OTHER frame shape at it directly and confirming the dispatcher is never called.
        let dispatcher = FakeDispatcher()
        let sink = DispatchSink(dispatcher: dispatcher)
        let sp = await ScriptedPipeline.make([sink], names: ["sink"])

        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(ConfirmationRequestFrame(brief: "add a retry"))
        await sp.push(TranscriptionFrame(text: "add a retry"))
        await sp.settle()

        #expect(dispatcher.briefs.isEmpty)
    }

    // MARK: - Invariant I8: a DispatchFrame produced in the current epoch always reaches the sink

    @Test("I8: a DispatchFrame produced in the current epoch always reaches DispatchSink")
    func i8ADispatchFrameAlwaysReachesTheSink() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.reply(sp, "yes")
        await Self.waitFor { dispatcher.briefs == ["add a retry to the upload path"] }

        #expect(dispatcher.briefs == ["add a retry to the upload path"])
    }

    // MARK: - A second proposal while already pending

    @Test("a second dispatch proposal arriving while already pending is dropped, not merged or replaced")
    func aSecondProposalWhilePendingIsDropped() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "first brief")
        await Self.open(sp, brief: "second brief")
        await Self.reply(sp, "yes")
        await Self.waitFor { dispatcher.briefs == ["first brief"] }

        #expect(dispatcher.briefs == ["first brief"])
        let calls = await classifier.calls
        #expect(calls.map(\.brief) == ["first brief"])
    }

    // MARK: - Classifier failure

    @Test("a classifier failure resolves the turn as failed, not as a silent hang or a dispatch")
    func classifierFailureResolvesAsFailed() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(classifierError: StubError())

        await Self.open(sp)
        await Self.reply(sp, "yes")

        await Self.waitForFrame(sp, at: 2) {
            if case .failed = ($0 as? OutcomeFrame)?.outcome { return true }
            return false
        }

        #expect(dispatcher.briefs.isEmpty)
        let sinkFrames = await sp.frames(at: 2)
        let failed = Self.outcomes(sinkFrames).contains { if case .failed = $0 { return true }; return false }
        #expect(failed)
    }

    // MARK: - Dispatcher failure

    @Test("a dispatcher failure is reported, never swallowed")
    func dispatcherFailureIsReported() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm, dispatcherError: StubError())

        await Self.open(sp)
        await Self.reply(sp, "yes")

        // `DispatchSink` pushes this failure itself — vacuous against ITS OWN tap (index 2, what it
        // RECEIVED); the tail (index 3) is what it pushes to.
        await Self.waitForFrame(sp, at: 3) {
            if case .failed = ($0 as? OutcomeFrame)?.outcome { return true }
            return false
        }

        #expect(dispatcher.briefs.isEmpty)
        let tailFrames = await sp.frames(at: 3)
        let failed = Self.outcomes(tailFrames).contains { if case .failed = $0 { return true }; return false }
        #expect(failed)
    }

    // MARK: - The question the user can actually hear and see
    // Nothing turned it into speech, `SpeakerSink` only consumes `TTSTextFrame`, and no
    // `StateFrame(.confirming(_))` existed anywhere in the app — `VoicePanel.confirmingRow` had no producer
    // at all.

    /// Records what was played and returns immediately.
    private actor InstantPlayer: UtterancePlaying {
        private(set) var played: [String] = []
        func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
            played.append(chunk.text)
            onStart()
        }
        func cancelCurrent() async {}
    }

    private static func presentingRig(
        decision: ConfirmationDecision = .confirm
    ) async -> (sp: ScriptedPipeline, player: InstantPlayer, dispatcher: FakeDispatcher) {
        let controller = InterruptionController()
        let dispatcher = FakeDispatcher()
        // Only `.confirmEverything` asks; the default sends at once.
        let gate = ConfirmationGate(
            classifier: FakeClassifier(decision: decision),
            policy: .confirmEverything,
            timeoutSeconds: 0,
            sleep: neverSleep
        )
        let player = InstantPlayer()
        let sp = await ScriptedPipeline.make(
            [
                controller,
                gate,
                DispatchSink(dispatcher: dispatcher),
                SpeechChunkerProcessor(),
                SpeakerSink(queue: SpeechQueue(player: player), history: nil),
                TraceProcessor(clock: { 0 }),
                OutcomeGate(),
            ],
            names: ["controller", "gate", "sink", "chunker", "speaker", "trace", "outcomeGate"]
        )
        return (sp, player, dispatcher)
    }

    /// The tail tap — everything `TraceProcessor` pushed downstream.
    private static let presentingTailIndex = 6

    private static func states(_ frames: [any Frame]) -> [ConversationState] {
        frames.compactMap { ($0 as? StateFrame)?.state }
    }

    @Test("a confirmation is spoken aloud, after whatever the model had already said")
    func theConfirmationIsSpoken() async throws {
        let (sp, player, _) = await Self.presentingRig()

        // The model says something and then calls the tool.
        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "That one I should check"))
        await Self.open(sp, brief: "delete the auth module")
        // The question waits for the reply it arrived in to be heard.
        await sp.push(LLMResponseEndFrame(stopReason: nil))

        let expected = ConfirmationGate.spokenRequest(for: "delete the auth module")
        let heard = await waitUntil(3) { await player.played.contains(expected) }
        let played = await player.played
        #expect(heard, """
            the user must HEAR the question they are being asked; \
            the player got \(played)
            """)

        #expect(played == ["That one I should check", expected],
                "the pending half-sentence is spoken first, then the question; got \(played)")
        #expect(expected.contains("delete the auth module"),
                "the question has to name what it is asking about")
    }

    @Test("the spoken prompt never asks for a one-word answer, because a one-word answer cannot be heard")
    func theSpokenPromptDoesNotAskForASingleWord() {
        // This pins the copy rather than the mechanism on purpose: the real fix is (detect the miss) plus
        // ensuring a meaningful partial is emitted while an answer is pending. Until one of those lands, the
        // prompt must not ask for something the ASR does not produce.
        for brief in ["delete the auth module", ""] {
            let prompt = ConfirmationGate.spokenRequest(for: brief)

            #expect(prompt.localizedCaseInsensitiveContains("say yes or no") == false,
                    "the prompt must not ask for a bare yes or no; got \(prompt)")
            #expect(prompt.localizedCaseInsensitiveContains("yes go ahead"),
                    "the prompt has to offer a phrase long enough to be decoded; got \(prompt)")
            #expect(prompt.localizedCaseInsensitiveContains("no stop"),
                    "the negative answer needs a decodable phrasing too; got \(prompt)")
        }
    }

    /// The speaker plays the restatement; the pane must show that same sentence, not the brief on its own —
    /// two renderings of one question are two questions to the person answering.
    @Test("the restatement reaches the panel, not just the speaker")
    func theRenderedPromptCarriesTheRestatement() async throws {
        let (sp, _, _) = await Self.presentingRig()

        await Self.open(sp, brief: "delete the auth module",
                        understood: "You want the auth module gone.")

        let rendered = await Self.waitForFrame(sp, at: Self.presentingTailIndex) {
            ($0 as? StateFrame)?.state == .confirming(ConfirmationPrompt(
                brief: "delete the auth module", understood: "You want the auth module gone."
            ))
        }
        #expect(rendered, "the panel would otherwise show a different question from the one it asked")
    }

    @Test("a confirmation puts the panel into .confirming and holds it there while the question plays")
    func theConfirmationIsRendered() async throws {
        let (sp, _, _) = await Self.presentingRig()

        await Self.open(sp, brief: "delete the auth module")

        let rendered = await Self.waitForFrame(sp, at: Self.presentingTailIndex) {
            ($0 as? StateFrame)?.state == .confirming(ConfirmationPrompt(brief: "delete the auth module"))
        }
        #expect(rendered, "nothing populated VoicePanel.confirmingRow before this")

        // …and it is still the state after the question's own audio has started and stopped.
        await sp.settle()
        let tail = await Self.states(sp.frames(at: Self.presentingTailIndex))
        #expect(tail.last == .confirming(ConfirmationPrompt(brief: "delete the auth module")),
                "the question must still be on screen while an answer is possible; states were \(tail)")
        #expect(!tail.contains(.speaking),
                "speaking the question must not erase the question; states were \(tail)")
    }

    @Test("answering the question takes the panel back off it")
    func resolvingTheConfirmationClearsTheRenderedPrompt() async throws {
        let (sp, _, dispatcher) = await Self.presentingRig(decision: .confirm)

        await Self.open(sp, brief: "delete the auth module")
        await Self.waitForFrame(sp, at: Self.presentingTailIndex) {
            ($0 as? StateFrame)?.state == .confirming(ConfirmationPrompt(brief: "delete the auth module"))
        }

        await Self.reply(sp, "yes, go ahead")
        await Self.waitFor { dispatcher.briefs == ["delete the auth module"] }

        // The negative control for the test above: holding `.confirming` across the states that would clear
        // it must not turn into holding it forever.
        let cleared = await waitUntil(3) {
            await Self.states(sp.frames(at: Self.presentingTailIndex)).last == .listening
        }
        let tail = await Self.states(sp.frames(at: Self.presentingTailIndex))
        #expect(cleared, "a resolved confirmation must come down; states were \(tail)")
    }

    // MARK: -: it states back what it understood, before it goes
    // That proves nothing was understood; it only proves a string exists.

    private static func spokenText(_ frames: [any Frame]) -> [String] {
        frames.compactMap { ($0 as? TTSTextFrame)?.chunk.text }
    }

    private static func normalizedSpokenText(_ frames: [any Frame]) -> String {
        Self.spokenText(frames).joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    @Test("the question speaks the model's restatement, not the brief it is about to type")
    func theQuestionSpeaksTheUnderstanding() async throws {
        let (sp, _, _, _) = await Self.rig(decision: .confirm)

        await Self.open(
            sp,
            brief: "add exponential backoff to Uploader.send and cover it in UploaderTests",
            understood: "You want the upload to keep trying instead of giving up on the first failure."
        )

        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        let spoken = Self.spokenText(await sp.frames(at: 2)).joined(separator: " ")
        #expect(spoken.contains("You want the upload to keep trying instead of giving up on the first failure."),
                "the person must hear what it understood; got \(spoken)")
        #expect(spoken.contains("Shall I go ahead?"))
        #expect(!spoken.contains("UploaderTests"),
                "the instruction for the agent is not the sentence for the person; got \(spoken)")
    }

    @Test("the DispatchFrame still carries the brief, never the restatement")
    func theDispatchStillCarriesTheBrief() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path", understood: "You want uploads to retry.")
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { !dispatcher.briefs.isEmpty }

        #expect(dispatcher.briefs == ["add a retry to the upload path"],
                "the agent is sent the instruction, not the sentence the person heard")
    }

    /// A model that ignores the schema must still be confirmable — never silently dispatched, and never asked
    /// a question with a hole in it.
    @Test("with no restatement the question falls back to echoing the brief, exactly as before")
    func anEmptyUnderstandingFallsBackToTheBrief() async throws {
        let (sp, _, _, _) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "delete the auth module")

        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        let spoken = Self.spokenText(await sp.frames(at: 2)).joined(separator: " ")
        #expect(spoken == ConfirmationGate.spokenRequest(for: "delete the auth module"))
        #expect(spoken.contains("delete the auth module"), "got \(spoken)")
        #expect(spoken.contains("Say yes go ahead, or no stop."))
    }

    /// The panel renders the same understanding the speaker plays, from the same frame — a pane and a prompt
    /// that disagree read as two different questions.
    @Test("the ConfirmationRequestFrame carries the restatement so the panel can show it")
    func theRequestFrameCarriesTheUnderstanding() async throws {
        let (sp, _, _, _) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry", understood: "You want uploads to retry.")

        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }
        let requests = await sp.frames(at: 2).compactMap { $0 as? ConfirmationRequestFrame }
        #expect(requests.map(\.brief) == ["add a retry"])
        #expect(requests.map(\.understood) == ["You want uploads to retry."])
    }

    // MARK: - The gate stays in the path, the question does not

    /// A brief under an immediate-dispatch policy is not worth a "shall I go ahead?" — but it still has to be
    /// a `DispatchFrame`, minted HERE, or the type-level guarantee ("an unconfirmed dispatch is
    /// unexpressible") has a second door.
    @Test("an immediate-policy brief becomes a DispatchFrame at once — no question spoken, no reply awaited")
    func lookUpSkipsTheQuestion() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(
            decision: .cancel, policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "which files call ProcessRunner?"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.brief) == ["which files call ProcessRunner?"])
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude)])

        let sinkFrames = await sp.frames(at: 2)
        #expect(Self.dispatchFrames(sinkFrames).map(\.kind) == [.lookup(.claude)])
        #expect(!sinkFrames.contains { $0 is ConfirmationRequestFrame }, "no question was asked")
        #expect(!sinkFrames.contains { $0 is TTSTextFrame }, "and nothing was spoken by the gate")
        #expect(await classifier.calls.isEmpty, "no reply was classified — none was asked for")

        await Self.waitForFrame(sp, at: 3) {
            if case let .dispatched(_, spoken, _) = ($0 as? OutcomeFrame)?.outcome {
                return spoken.isEmpty
            }
            return false
        }
        let tail = await sp.frames(at: 3)
        #expect(Self.outcomes(tail) == [.dispatched(
            brief: "which files call ProcessRunner?",
            spoken: "",
            // Nobody was asked, so the UI presents the real pending state.
            announces: .append
        )])
    }

    // MARK: -: one tool

    /// Codex is a different AGENT, not a different destination, so it rides as a field on the one call.
    @Test("the agent field on the one tool is what picks the runner")
    func theAgentFieldPicksTheRunner() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: "send_to_session",
                                    input: ["brief": "read the confirmation gate", "agent": "codex"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.codex)])
    }

    /// An agent nobody can spell is still the board's own agent.
    @Test("an absent or unreadable agent is the board's own Claude, never a refusal")
    func anUnreadableAgentIsClaude() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: "send_to_session", input: ["brief": "who calls this?"]))
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        await sp.push(ToolCallFrame(name: "send_to_session",
                                    input: ["brief": "and what calls that?", "agent": "gemini"]))

        await Self.waitFor { dispatcher.confirmed.count == 2 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude), .lookup(.claude)])
    }

    /// Under the DEFAULT policy a question goes straight through and nobody is asked anything — which is now
    /// the explicit behavior of every policy except `confirmEverything`.
    @Test("under the default policy a brief goes with no question at all")
    func theDefaultPolicySendsAReversibleBriefUnasked() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: "send_to_session",
                                    input: ["brief": "read the confirmation gate",
                                            "understood": "You want to know how the gate works."]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.brief) == ["read the confirmation gate"])
        #expect(await classifier.calls.isEmpty, "nobody was asked, so no reply was read")
        let asked = Self.spokenText(await sp.frames(at: 2))
        #expect(asked.isEmpty, "no question was spoken; got \(asked)")
    }

    /// The restatement is what the person hears, and it must not be displaced by the departure sentence the
    /// old `look_up`-under-`.confirmEverything` path spoke — that sentence was a fallback for a tool with no
    /// `understood` field, and there is no such tool any more.
    @Test("the question still speaks the restatement rather than naming the agent")
    func theQuestionStillSpeaksTheRestatement() async throws {
        let (sp, _, _, _) = await Self.rig(policy: .confirmEverything)

        await sp.push(ToolCallFrame(name: "send_to_session",
                                    input: ["brief": "merge PR 22",
                                            "understood": "You want PR 22 merged now that CI is green."]))

        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        let asked = Self.spokenText(await sp.frames(at: 2)).joined(separator: " ")
        #expect(asked.contains("You want PR 22 merged now that CI is green."), "got \(asked)")
        #expect(!asked.contains("Shall I go ahead? merge PR 22"),
                "the brief is the instruction, not what the person is asked about; got \(asked)")
    }

    /// After "yes go ahead" the person heard NOTHING: everything the voice model sends is `.lookup` now,
    /// `DispatchSink` still produces `.dispatched`, and `SpeakerSink` speaks it.
    @Test("a brief released on a yes is acknowledged aloud, whatever lane it leaves on")
    func aConfirmedBriefIsAcknowledgedAloud() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(
            decision: .confirm, policy: .confirmEverything
        )

        await Self.open(sp, brief: "merge PR 22", understood: "You want PR 22 merged.")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.confirmed.count == 1 }

        let acknowledgement = DispatchSink.silentDispatchConfirmation
        await Self.waitForFrame(sp, at: 3) {
            if case let .dispatched(_, spoken, _) = ($0 as? OutcomeFrame)?.outcome {
                return spoken == acknowledgement
            }
            return false
        }
        let spokenOutcomes = Self.outcomes(await sp.frames(at: 3)).compactMap { outcome -> String? in
            if case let .dispatched(_, spoken, _) = outcome { return spoken }
            return nil
        }
        #expect(spokenOutcomes == [acknowledgement],
                "silence after a yes is the one outcome the person cannot account for")
    }

    /// A brief nobody was asked about opens the UI from the decoded tool call, not from a sentence that a
    /// barge-in can erase.
    @Test("a brief released without a question has no synthetic announcement")
    func anUnaskedBriefHasNoSyntheticAnnouncement() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "who calls this?"]))
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        await Self.waitForFrame(sp, at: 3) {
            if case let .dispatched(_, spoken, _) = ($0 as? OutcomeFrame)?.outcome {
                return spoken.isEmpty
            }
            return false
        }
        #expect(Self.outcomes(await sp.frames(at: 3)) == [.dispatched(
            brief: "who calls this?", spoken: "",
            announces: .append
        )])
    }

    // MARK: -: only unanswered questions wait for the mouth
    // A dispatch under an immediate policy is committed when its tool call arrives. Its spoken
    // acknowledgement can be interrupted, but the interruption must not retroactively cancel the authorized
    // work.

    @Test("an unasked release commits while its reply is still playing")
    func anUnaskedReleaseCommitsWhileReplyPlays() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        // The model said something before it called the tool, so there is audio to wait for.
        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "You're right, I do have that context."))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "how copy-paste works"]))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })
        #expect(dispatcher.confirmed.first?.brief == "how copy-paste works")
    }

    @Test("a tool-only unasked release commits before its reply ends")
    func aToolOnlyReplyCommitsImmediately() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "who calls this?"]))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })
    }

    @Test("a barge-in after an unasked release keeps the committed brief")
    func aBargeInAfterAnUnaskedReleaseKeepsTheCommittedBrief() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(LLMResponseStartFrame())
        await sp.push(LLMTextFrame(delta: "You're right, I do have that context."))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "how copy-paste works"]))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })

        await sp.run(.interrupt)
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        await sp.push(TTSControl.stop)
        await sp.settle()

        #expect(dispatcher.confirmed.map(\.brief) == ["how copy-paste works"],
                "an interruption may stop acknowledgement speech, never authorized work")
    }

    // MARK: -: intent is carried without gating dispatch

    @Test("a brief the model calls a read dispatches immediately and carries its intent")
    func aReadSkipsTheFloor() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "who calls this?",
                                            VoiceTool.intentKey: "read"]))
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })
        let minted = Self.dispatchFrames(await sp.frames(at: 2))
        #expect(minted.first?.intent == .read, "what the gate acted on rides on the frame")
    }

    @Test("a brief the model calls a change dispatches immediately and carries its intent")
    func aChangeStillGoesToTheFloor() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "add a retry to the upload path",
                                            VoiceTool.intentKey: "change"]))
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })
        #expect(Self.dispatchFrames(await sp.frames(at: 2)).first?.intent == .change)
    }

    @Test("an unreadable intent still dispatches and is carried as nil")
    func anUnreadableIntentTakesTheFloor() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(LLMResponseStartFrame())
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "who calls this?",
                                            VoiceTool.intentKey: "lookup"]))
        await sp.push(LLMResponseEndFrame(stopReason: nil))
        #expect(await Self.waitFor { dispatcher.confirmed.count == 1 })
        #expect(Self.dispatchFrames(await sp.frames(at: 2)).first?.intent == nil)
    }

    // MARK: -: the gate carries the relatedness claim, and the click

    @Test("a look_up with no turn record has no origin island")
    func lookUpWithoutTheFlagClaimsNothing() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "list my Linear tickets"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.originIslandID == nil)
    }

    /// Decide writes the turn's record before the reply runs; the gate reads the turn's origin island from it.
    private static func recordTurn(from origin: Address) -> UUID {
        let op = UUID()
        TurnRecords.record(TurnRecord(plan: answerPlan(), turn: Decide.Turn(id: op, text: "", anchors: [origin])))
        return op
    }

    private static func answerPlan() -> Decide.TurnPlan {
        Decide.TurnPlan(intent: .answer, pieces: [], placement: .none, voiceBudget: .gistAndNudge,
                        source: .final, version: 1, actor: .localPerson)
    }

    /// A click on an island is a turn, and the island it was made on is what the answer is related to.
    @Test("a click's island rides from the user turn to the look-up it produced")
    func clickOriginReachesTheLookUp() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        let op = Self.recordTurn(from: Address(surface: "answer-1"))
        await sp.push(UserTurnFrame(text: "Why Forking the parent?", context: "a document",
                                    originIslandID: "answer-1", source: .click))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "why does it fork?"],
                                    operationID: op))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.originIslandID == "answer-1")
    }

    /// And it must not outlive its turn.
    @Test("a spoken turn clears the last click's island — a new question is not the old island's child")
    func aSpokenTurnClearsTheClickOrigin() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites)

        await sp.push(UserTurnFrame(text: "Why Forking the parent?", context: "a document",
                                    originIslandID: "answer-1", source: .click))
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "list my Linear tickets"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.originIslandID == nil)
    }

    // MARK: -: the anchor reaches the run

    /// The turn was asked WITH a paragraph highlighted, so the look-up it produced is an answer about that
    /// paragraph — and the run has to say so, because the island it lands in is decided long after the tool
    /// call that knew.
    @Test("a look_up on an anchored turn seals the subject document and block")
    func anAnchoredLookUpSealsItsSubject() async throws {
        let traces = GateTraceBox()
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites, traces: traces)

        let op = Self.recordTurn(from: Address(surface: "answer-1", part: "s2"))
        await sp.push(UserTurnFrame(text: "why does that happen?", context: "the block",
                                    originIslandID: "answer-1", originBlockID: "s2", source: .speech))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "why does it fork?"],
                                    operationID: op))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.subjectIslandID == "answer-1")
        #expect(dispatcher.confirmed.first?.subjectBlockID == "s2")
        #expect(traces.lines.contains { $0.contains("anchor: island=answer-1 block=s2 answered=lookup") },
                "the trace names what the answer is about and how it was answered; got \(traces.lines)")
    }

    /// The other outcome, and the one no dispatcher ever sees: the model simply answered in words.
    @Test("a direct reply on an anchored turn is traced as answered directly")
    func aDirectReplyOnAnAnchoredTurnIsTraced() async throws {
        let traces = GateTraceBox()
        let (sp, _, _, _) = await Self.rig(traces: traces)

        let op = Self.recordTurn(from: Address(surface: "answer-1", part: "s2"))
        await sp.push(UserTurnFrame(text: "why does that happen?", context: "the block",
                                    originIslandID: "answer-1", originBlockID: "s2", source: .speech))
        await sp.push(TurnPlanFrame(plan: Self.answerPlan(), turnID: op))
        await sp.push(LLMResponseEndFrame(stopReason: "end_turn"))

        _ = await Self.waitFor {
            traces.lines.contains { $0.contains("answered=direct") }
        }
        #expect(traces.lines.contains { $0.contains("anchor: island=answer-1 block=s2 answered=direct") },
                "got \(traces.lines)")
    }

    /// And an ordinary question, asked with nothing selected, carries nothing: the rule is that an unanchored
    /// answer mints a new island, so a subject invented here would land an answer inside a document nobody
    /// pointed at.
    @Test("an unanchored turn seals no subject and traces no anchor")
    func anUnanchoredTurnSealsNothing() async throws {
        let traces = GateTraceBox()
        let (sp, _, _, dispatcher) = await Self.rig(policy: .confirmWrites, traces: traces)

        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "list my Linear tickets"]))
        await sp.push(LLMResponseEndFrame(stopReason: "tool_use"))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.subjectIslandID == nil)
        #expect(dispatcher.confirmed.first?.subjectBlockID == nil)
        #expect(!traces.lines.contains { $0.contains("anchor:") }, "got \(traces.lines)")
    }

    /// Under `.confirmEverything` a `look_up` does NOT take the unasked fast path — it goes through `open`
    /// and is minted only when the person says yes — so the anchor line has to be written at the mint, off
    /// the anchor the box was opened with.
    @Test("under confirmEverything an anchored look_up still seals and traces at the mint")
    func anAnchoredLookUpHeldForConfirmationStillSealsItsSubject() async throws {
        let traces = GateTraceBox()
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm,
                                                    policy: .confirmEverything,
                                                    traces: traces)

        let op = Self.recordTurn(from: Address(surface: "answer-1", part: "s2"))
        await sp.push(UserTurnFrame(text: "why does that happen?", context: "the block",
                                    originIslandID: "answer-1", originBlockID: "s2", source: .speech))
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "why does it fork?"],
                                    operationID: op))
        await sp.push(LLMResponseEndFrame(stopReason: "tool_use"))
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        #expect(!traces.lines.contains { $0.contains("answered=direct") },
                "a look-up being asked about is not a reply in words; got \(traces.lines)")

        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.confirmed.count == 1 }

        #expect(dispatcher.confirmed.first?.subjectIslandID == "answer-1")
        #expect(dispatcher.confirmed.first?.subjectBlockID == "s2")
        #expect(traces.lines.contains { $0.contains("anchor: island=answer-1 block=s2 answered=lookup") },
                "got \(traces.lines)")
    }

    /// One gate, N verbs.
    @Test("every agent mints a DispatchFrame carrying that verb, and only here",
          arguments: HarnessRegistry.current.ids)
    func everyVerbIsMintedByTheGate(verb: LookupVerb) async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(
            decision: .cancel, policy: .confirmWrites)
        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "q for \(verb.rawValue)", VoiceTool.agentKey: verb.rawValue]
        ))
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(verb)])
        #expect(await classifier.calls.isEmpty)
        let sinkFrames = await sp.frames(at: 2)
        #expect(!sinkFrames.contains { $0 is ConfirmationRequestFrame })
    }

    // MARK: -: who is asking, sealed onto the brief

    /// The listener says who is asking on the call it was already making; the gate is where that reaches a
    /// frame, and it must reach it at THE SAME single mint the brief does — a second push carrying the reader
    /// would be a second door into the sink.
    @Test("a tool call naming the reader mints one DispatchFrame carrying it, and one ConfirmedBrief")
    func theReaderRidesTheOneMint() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel,
                                                    policy: .confirmWrites)
        let reader = "Asked about the dispatch path twice today; knows the gate holds briefs.\nA how-does question."
        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "how does a turn reach the author?", VoiceTool.readerKey: reader]
        ))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.reader) == [reader])

        let minted = Self.dispatchFrames(await sp.frames(at: 2))
        #expect(minted.count == 1, "one mint, whatever rides on it")
        #expect(minted.first?.reader == reader)
    }

    /// The board's first question knows nothing about the person, and the author is the one party that
    /// supplies a default for that — the gate must not invent one on the way past.
    @Test("a tool call with no reader mints a DispatchFrame whose reader is nil")
    func noReaderStaysNil() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel,
                                                    policy: .confirmWrites)
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "what is the gate?"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.first?.reader == nil)
        #expect(Self.dispatchFrames(await sp.frames(at: 2)).first?.reader == nil)
    }

    // MARK: - The form they asked for, and their own words

    /// The listener is the only party that hears the verb and the words, so both are read off the tool call
    /// here and ride the same single mint the brief and the reader do.
    @Test("a tool call naming form and said mints a DispatchFrame and a ConfirmedBrief carrying both")
    func formAndSaidTravelThroughTheGate() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel,
                                                    policy: .confirmWrites)
        let said = "How does Pocket turn a sentence into audio? Walk me through one."
        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "explain pocket", VoiceTool.formKey: "walk", VoiceTool.saidKey: said]
        ))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        let confirmed = try #require(dispatcher.confirmed.first)
        let dispatch = try #require(Self.dispatchFrames(await sp.frames(at: 2)).first)
        #expect(dispatch.form == .walk)
        #expect(dispatch.said == said)
        #expect(confirmed.form == .walk)
        #expect(confirmed.said == dispatch.said)
    }

    /// A value outside the five is a model that got sloppy, not a failure: the brief still has to reach the
    /// session, and the author falls back on its own default order.
    @Test("an unknown form value is dropped, not an error")
    func unknownFormIsDropped() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel,
                                                    policy: .confirmWrites)
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "x", VoiceTool.formKey: "movie"]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        let minted = Self.dispatchFrames(await sp.frames(at: 2))
        #expect(minted.count == 1, "the brief still goes")
        #expect(minted.first?.form == nil)
        #expect(dispatcher.confirmed.first?.form == nil)
    }

    /// The form arrives as the model wrote it, and a model that pads or capitalises the word meant the form it named.
    @Test("a form that arrives padded and capitalised is still the form it names")
    func paddedFormIsRead() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel,
                                                    policy: .confirmWrites)
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": "x", VoiceTool.formKey: " Walk "]))

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        let minted = Self.dispatchFrames(await sp.frames(at: 2))
        #expect(minted.first?.form == .walk)
        #expect(dispatcher.confirmed.first?.form == .walk)
    }

    /// A held brief can sit open across several turns, so form and said are read WITH the tool call and
    /// carried, exactly as the reader is.
    @Test("form and said survive a confirmation question and reach the sink on the yes")
    func formAndSaidSurviveTheQuestion() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)
        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "add a retry", VoiceTool.formKey: "compare",
                    VoiceTool.saidKey: "Which retry is better here?"]
        ))
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(sp, "yes go ahead")

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.form) == [.compare])
        #expect(dispatcher.confirmed.map(\.said) == ["Which retry is better here?"])
    }

    /// A held brief can sit open across several turns, so the reader is read WITH the tool call and carried,
    /// exactly as `continues_previous` and the anchor are — not re-read when the person finally says yes.
    @Test("a reader survives a confirmation question and reaches the sink on the yes")
    func theReaderSurvivesTheQuestion() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)
        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "add a retry", VoiceTool.readerKey: "Wrote this file last week."]
        ))
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(sp, "yes go ahead")

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.reader) == ["Wrote this file last week."])
    }

    /// Since the voice path mints one lane.
    @Test("a confirmed brief leaves on the board's own lane, whatever it asked for")
    func aConfirmedBriefLeavesOnTheLookupLane() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)
        await Self.open(sp, brief: "add a retry")
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude)])
    }

    // MARK: -: how much asking you want

    @Test("the default policy is still confirmWrites")
    func theDefaultPolicyIsConfirmWrites() {
        #expect(DispatchPolicy.allCases.count == 3)
        // Not merely a nice default — an install that never opens Settings must behave exactly as it did
        // before this setting existed.
        #expect(VoiceTuningSettings(firstChunkCharacters: 40).dispatchPolicy == .confirmWrites)
    }

    // confirmEverything

    /// Codex is still named — `codexDepartureIsSpoken` is what pins that half.
    @Test("confirmEverything asks about a read too, and dispatches it on yes")
    func confirmEverythingAsksAboutLookups() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(
            decision: .confirm, policy: .confirmEverything
        )

        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name, input: ["brief": "which files call ProcessRunner?"]
        ))

        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        let asked = Self.spokenText(await sp.frames(at: 2)).joined(separator: " ")
        #expect(asked.contains("Shall I go ahead?"), "got \(asked)")
        #expect(!asked.localizedCaseInsensitiveContains("background agent"),
                "the board's own agent is the only one there is, so naming it says nothing; got \(asked)")
        #expect(asked.contains("which files call ProcessRunner?"), "got \(asked)")
        #expect(dispatcher.confirmed.isEmpty, "nothing goes before the answer does")

        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude)])
        #expect(dispatcher.confirmed.map(\.brief) == ["which files call ProcessRunner?"])
        #expect(await classifier.calls.count == 1, "the reply is read by the same classifier")
    }

    /// Handing a brief to a different vendor's agent is genuinely a different thing to agree to, so it is
    /// said out loud whatever else the question carries.
    @Test("a Codex brief names Codex in the question, alongside the restatement")
    func codexDepartureIsSpoken() async throws {
        let (sp, _, _, _) = await Self.rig(policy: .confirmEverything)

        await sp.push(ToolCallFrame(
            name: VoiceTool.sendToSession.name,
            input: ["brief": "merge PR 22", "understood": "You want PR 22 merged.",
                    VoiceTool.agentKey: "codex"]
        ))

        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        let asked = Self.spokenText(await sp.frames(at: 2)).joined(separator: " ")
        #expect(asked.contains("I'll hand this to Codex."), "got \(asked)")
        #expect(asked.contains("You want PR 22 merged."),
                "and the restatement is still what they are agreeing to; got \(asked)")
    }

    @Test("confirmEverything drops a lookup that is refused, and reports it abandoned")
    func confirmEverythingCanCancelALookup() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .cancel, policy: .confirmEverything)

        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name, input: ["brief": "check the release notes"]))
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        await Self.reply(sp, "no stop")

        await Self.waitForFrame(sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }
        #expect(dispatcher.confirmed.isEmpty)
    }

    @Test("confirmEverything asks about work")
    func confirmEverythingStillAsksAboutWork() async throws {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm, policy: .confirmEverything)

        await Self.open(sp, brief: "add a retry", understood: "You want uploads to retry.")
        #expect(dispatcher.confirmed.isEmpty)
        await Self.reply(sp, "yes go ahead")
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude)])
    }

    @Test("confirmWrites dispatches every brief without a classifier or question")
    func confirmWritesDispatchesImmediately() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(policy: .confirmWrites)
        await Self.open(sp, brief: "push the branch")
        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(await classifier.calls.isEmpty)
        #expect(Self.spokenText(await sp.frames(at: 2)).isEmpty)
    }

    @Test("agentDecides sends work at once, and says it went without asking")
    func agentDecidesDispatchesReversibleWork() async throws {
        let (sp, _, classifier, dispatcher) = await Self.rig(policy: .agentDecides)

        await Self.open(sp, brief: "add a retry to the upload path", understood: "You want uploads to retry.")

        await Self.waitFor { dispatcher.confirmed.count == 1 }
        #expect(dispatcher.confirmed.map(\.brief) == ["add a retry to the upload path"])
        #expect(dispatcher.confirmed.map(\.kind) == [.lookup(.claude)])
        #expect(await classifier.calls.isEmpty, "no reply was asked for, so none is classified")

        let asked = Self.spokenText(await sp.frames(at: 2))
        #expect(asked.isEmpty, "no question was spoken; got \(asked)")

        // The decoded tool call drives Canvas's pending-dispatch sheet.
        await Self.waitForFrame(sp, at: 3) {
            if case let .dispatched(_, spoken, _) = ($0 as? OutcomeFrame)?.outcome {
                return spoken.isEmpty
            }
            return false
        }
        #expect(Self.outcomes(await sp.frames(at: 3))
                == [.dispatched(brief: "add a retry to the upload path",
                                spoken: "",
                                announces: .append)])
    }

    // MARK: - A consent question

    /// An agent stopped to ask, or a tool call is blocked on the person.
    private static func consentRig(
        reading: PermissionReplyReading = .answer(.allow),
        classifierError: Error? = nil,
        action: ConsentReplyAction = .close,
        timeoutSeconds: TimeInterval = 60,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = neverSleep
    ) async -> (sp: ScriptedPipeline, answers: ConsentReplyBox, classifier: FakeConsentClassifier) {
        let rig = await consentGateRig(reading: reading, classifierError: classifierError, action: action,
                                       timeoutSeconds: timeoutSeconds, sleep: sleep)
        return (rig.sp, rig.answers, rig.classifier)
    }

    private static func consentGateRig(
        reading: PermissionReplyReading = .answer(.allow),
        readings: [PermissionReplyReading] = [],
        classifierError: Error? = nil,
        action: ConsentReplyAction = .close,
        asCoordinator: Bool = false,
        timeoutSeconds: TimeInterval = 60,
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async -> Void = neverSleep
    ) async -> (sp: ScriptedPipeline, answers: ConsentReplyBox, classifier: FakeConsentClassifier,
                gate: ConfirmationGate) {
        let controller = InterruptionController()
        let classifier = FakeConsentClassifier(reading: reading, readings: readings, errorToThrow: classifierError)
        let answers = ConsentReplyBox(action: action, asCoordinator: asCoordinator)
        let gate = ConfirmationGate(
            classifier: FakeClassifier(decision: .confirm),
            // Under confirmEverything a brief is held for a question, so a confirmation can be open when a
            // consent question arrives.
            policy: .confirmEverything,
            timeoutSeconds: 0,
            consentClassifier: classifier,
            consentTimeoutSeconds: timeoutSeconds,
            onConsentReply: { id, outcome in answers.note(id, outcome) },
            now: now,
            sleep: sleep
        )
        let sink = DispatchSink(dispatcher: FakeDispatcher())
        let sp = await ScriptedPipeline.make(
            [controller, gate, sink, ScriptedTTS()],
            names: ["controller", "gate", "sink", "tts"]
        )
        return (sp, answers, classifier, gate)
    }

    private static func askConsent(_ sp: ScriptedPipeline, question: String = "The agent on canvas-mac wants to write app.py — allow?",
                                   consentID: String = "req-1", speak: Bool = true) async {
        await sp.push(ConsentQuestionFrame(question: question, consentID: consentID, speak: speak))
    }

    @Test("a consent question is spoken when asked to be")
    func consentQuestionIsSpoken() async {
        let (sp, _, _) = await Self.consentRig()
        await Self.askConsent(sp)

        await Self.waitForFrame(sp, at: 2) { ($0 as? TTSTextFrame)?.chunk.text.contains("write app.py") == true }
        let spoken = await sp.frames(at: 2).compactMap { ($0 as? TTSTextFrame)?.chunk.text }
        #expect(spoken.contains { $0.contains("wants to write app.py") })
    }

    /// The event path already said the question; the gate only listens for the answer, so it says nothing itself.
    @Test("a consent question armed silently is not spoken twice, and still takes the answer")
    func silentConsentQuestionListens() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "c-silent", speak: false)
        await Self.reply(sp, "yes go ahead")

        await Self.waitFor { answers.all.count == 1 }
        let spoken = await sp.frames(at: 2).compactMap { ($0 as? TTSTextFrame)?.chunk.text }
        #expect(spoken.isEmpty, "the question was already said through the event path")
        #expect(answers.all.first?.consentID == "c-silent")
        #expect(answers.all.first?.outcome == .answered(.allow))
    }

    @Test("the next thing said is the answer, classified and handed back with its consent id")
    func replyResolvesTheConsent() async {
        let (sp, answers, classifier) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-7")
        await Self.reply(sp, "yeah go on")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.consentID == "req-7")
        #expect(answers.all.first?.outcome == .answered(.allow))
        #expect(await classifier.calls.first?.reply == "yeah go on")
    }

    @Test("allow all edits is its own answer, not a plain allow")
    func allowAllIsDistinct() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allowAll))
        await Self.askConsent(sp)
        await Self.reply(sp, "allow all edits")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .answered(.allowAll))
    }

    @Test("a refusal comes back as a refusal")
    func denyResolves() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.deny))
        await Self.askConsent(sp)
        await Self.reply(sp, "no, not that one")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .answered(.deny))
    }

    @Test("a conditional yes is handed back with the person's words, and closes the question")
    func conditionalYesCarriesTheWords() async {
        let (sp, answers, classifier) = await Self.consentRig(reading: .conditional)
        await Self.askConsent(sp, consentID: "c-cond")
        await Self.reply(sp, "yes, but only if it's under fifty dollars")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .conditional("yes, but only if it's under fifty dollars"))

        await Self.reply(sp, "yes")
        await sp.settle()
        #expect(await classifier.calls.count == 1, "a closed question reads no further replies")
    }

    /// Unrelated speech is handled as an ordinary turn now; the consent stays open elsewhere (island, bell)
    /// until its minute.
    @Test("an unrelated reply is handed on as a turn when the coordinator says so")
    func unrelatedReplyIsHandedOn() async {
        let (sp, answers, classifier) = await Self.consentRig(reading: .unrelated, action: .handOnTurn)
        await Self.askConsent(sp, consentID: "c-unrel")
        await Self.reply(sp, "what time is it in Tokyo")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .unrelated("what time is it in Tokyo"))
        #expect(await Self.waitForFrame(sp, at: 0) { ($0 as? UserTurnFrame)?.text == "what time is it in Tokyo" },
                "the reply goes back up as an ordinary turn")

        await Self.reply(sp, "yes")
        await sp.settle()
        #expect(await classifier.calls.count == 1, "the voice lane let go of the question")
    }

    /// Answered on the island, the bell or a notification: the voice lane lets go so the next sentence is an
    /// ordinary turn.
    @Test("a withdrawn consent question stops listening for an answer")
    func withdrawnConsentStopsListening() async {
        let (sp, answers, classifier) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "c-gone")
        await sp.push(ConsentWithdrawnFrame(consentID: "c-gone"))
        await Self.reply(sp, "yes")
        await sp.settle()

        #expect(await classifier.calls.isEmpty)
        #expect(answers.all.isEmpty)
    }

    // MARK: - The question stays open for its minute

    /// The unrelated reply is a turn; once that turn's reply ends, the gate claims the next turn (as
    /// `UserContextAggregator` asks it before making one) and reads it as a possible answer.
    private static func stepPastConsent(_ rig: (sp: ScriptedPipeline, answers: ConsentReplyBox,
                                                classifier: FakeConsentClassifier, gate: ConfirmationGate),
                                        consentID: String) async {
        await askConsent(rig.sp, consentID: consentID, speak: false)
        await reply(rig.sp, "what time is it in Tokyo")
        #expect(await waitForFrame(rig.sp, at: 0) { ($0 as? UserTurnFrame)?.text == "what time is it in Tokyo" })
        #expect(await rig.gate.claimsNextTurn() == false, "the unrelated reply's own turn is made as a turn")
        // That turn's reply ends.
        await rig.sp.push(LLMResponseEndFrame(stopReason: "end_turn"))
        await rig.sp.settle()
    }

    @Test("T5b: after an unrelated reply's turn ends, a yes within the minute reaches the coordinator")
    func yesAfterUnrelatedTurnReachesCoordinator() async {
        let rig = await Self.consentGateRig(readings: [.unrelated, .answer(.allow)], asCoordinator: true)
        await Self.stepPastConsent(rig, consentID: "c-later")

        // A turn the aggregator already made (it did not ask) is not read again, even though it arrives after
        // the reply ended.
        await rig.sp.push(TranscriptionFrame(text: "words of a turn already made"))
        await rig.sp.settle()
        #expect(await rig.classifier.calls.count == 1)

        #expect(await rig.gate.claimsNextTurn(), "the open consent takes the next reply first")
        await Self.reply(rig.sp, "yes")
        #expect(await Self.waitFor { rig.answers.all.count == 2 })
        #expect(rig.answers.all.last?.consentID == "c-later")
        #expect(rig.answers.all.last?.outcome == .answered(.allow))
        await rig.sp.settle()
        let turns = await rig.sp.frames(at: 0).compactMap { ($0 as? UserTurnFrame)?.text }
        #expect(!turns.contains("yes"), "the answer is not also a turn")
        #expect(await rig.gate.claimsNextTurn() == false, "an answered consent is let go")
    }

    @Test("T5b: a new request while the consent is still open is handed on as a turn, not swallowed")
    func newRequestWhileConsentOpenIsNotSwallowed() async {
        let rig = await Self.consentGateRig(readings: [.unrelated, .unrelated], asCoordinator: true)
        await Self.stepPastConsent(rig, consentID: "c-open")

        #expect(await rig.gate.claimsNextTurn())
        await Self.reply(rig.sp, "also open the pricing page")
        #expect(await Self.waitForFrame(rig.sp, at: 0) { ($0 as? UserTurnFrame)?.text == "also open the pricing page" },
                "the request goes up as an ordinary turn")
        let spoken = await rig.sp.frames(at: 2).compactMap { ($0 as? TTSTextFrame)?.chunk.text }
        #expect(spoken.isEmpty, "no reprompt and no 'first: yes or no'")
        #expect(await rig.gate.claimsNextTurn() == false, "it rests while that turn's reply runs")
    }

    @Test("T5b: an unreadable reply while the consent is still open is handed on as a turn, not re-asked")
    func unclearWhileConsentOpenIsHandedOn() async {
        let rig = await Self.consentGateRig(readings: [.unrelated, .unclear], asCoordinator: true)
        await Self.stepPastConsent(rig, consentID: "c-open")

        #expect(await rig.gate.claimsNextTurn())
        await Self.reply(rig.sp, "nose top")
        #expect(await Self.waitForFrame(rig.sp, at: 0) { ($0 as? UserTurnFrame)?.text == "nose top" })
        #expect(rig.answers.all.count == 1, "nothing about the consent was decided")
    }

    @Test("T5b: a consent answered elsewhere, or past its minute, stops claiming replies")
    func settledOrExpiredConsentStopsReading() async {
        let clock = TestClock()
        let rig = await Self.consentGateRig(readings: [.unrelated, .answer(.allow)], asCoordinator: true,
                                            now: { clock.now })
        await Self.stepPastConsent(rig, consentID: "c-a")
        await rig.sp.push(ConsentWithdrawnFrame(consentID: "c-a"))
        await rig.sp.settle()
        #expect(await rig.gate.claimsNextTurn() == false, "answered on the island: the gate lets go")

        let second = await Self.consentGateRig(readings: [.unrelated, .answer(.allow)], asCoordinator: true,
                                               now: { clock.now })
        await Self.stepPastConsent(second, consentID: "c-b")
        clock.advance(61)
        #expect(await second.gate.claimsNextTurn() == false, "past its minute the gate lets go")
        await Self.reply(second.sp, "yes")
        await second.sp.settle()
        #expect(await second.classifier.calls.count == 1, "a reply after the minute is not read")
        #expect(second.answers.all.count == 1)
    }

    /// The two kinds of pending must not be confusable.
    @Test("a dispatch tool call arriving while a consent question is pending is refused")
    func dispatchIsRefusedWhileConsentPending() async {
        let (sp, answers, _) = await Self.consentRig()
        await Self.askConsent(sp)
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        await Self.open(sp, brief: "push this to origin")
        await sp.settle()
        let dispatches = await Self.dispatchFrames(sp.frames(at: 2))
        #expect(dispatches.isEmpty, "a brief must never leave while a different question is open")
        #expect(answers.all.isEmpty, "and the consent question is not resolved by it either")
    }

    @Test("a consent question arriving while a confirmation is open says it could not ask")
    func consentRefusedWhileConfirmationPending() async {
        let (sp, answers, _) = await Self.consentRig()
        await Self.open(sp, brief: "add a retry")
        await Self.waitForFrame(sp, at: 2) { $0 is ConfirmationRequestFrame }

        await Self.askConsent(sp, consentID: "req-3")

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.consentID == "req-3")
        guard case .unanswered = answers.all.first?.outcome else {
            Issue.record("expected unanswered, got \(String(describing: answers.all.first?.outcome))")
            return
        }
    }

    /// The coordinator owns the minute.
    @Test("the gate's own clock lets go of the question without answering it")
    func gateClockLetsGoSilently() async {
        let (sp, answers, classifier) = await Self.consentRig(timeoutSeconds: 0, sleep: Self.immediateSleep)
        await Self.askConsent(sp, consentID: "req-4")
        await sp.settle()
        await Self.reply(sp, "yes")
        await sp.settle()

        #expect(answers.all.isEmpty, "the coordinator's minute decides; the gate reports nothing")
        #expect(await classifier.calls.isEmpty, "a released question reads no replies")
    }

    @Test("an empty reply is unheard: the question stays open for a real one")
    func emptyReplyIsUnheard() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-5")
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(StateFrame(state: .listening))
        await sp.settle()
        #expect(answers.all.isEmpty, "silence is not an answer")

        await Self.reply(sp, "allow")
        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .answered(.allow))
    }

    @Test("an interruption drops the question rather than leaving it half-open")
    func interruptionDropsTheConsent() async {
        let (sp, answers, _) = await Self.consentRig()
        await Self.askConsent(sp, consentID: "req-6")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        await sp.run(.interrupt)
        await Self.waitFor { answers.all.count == 1 }
        guard case .unanswered = answers.all.first?.outcome else {
            Issue.record("an abandoned question must be reported")
            return
        }

        await Self.reply(sp, "allow")
        await sp.settle()
        #expect(answers.all.count == 1, "a reply to a question that was dropped resolves nothing")
    }

    /// Pinned because this prose IS the mechanism: every answer has to be named or the model invents another.
    @Test("the consent classifier's instructions name every answer a person can give")
    func consentInstructionsNameTheAnswers() {
        let text = PermissionAnswer.classifierInstructions
        for answer in ["allow", "allow_all", "deny", "conditional", "unrelated", "unclear"] {
            #expect(text.contains(answer), "the wire shape must name \(answer)")
        }
        #expect(text.lowercased().contains("all edits"))
    }

    @Test("the instructions name the phrases the question actually asks for")
    func consentInstructionsNameThePhrases() {
        let text = PermissionAnswer.classifierInstructions.lowercased()
        for phrase in ["yes allow it", "no deny it", "allow all edits"] {
            #expect(text.contains(phrase), "the prompt asks for \"\(phrase)\" out loud")
        }
    }

    // MARK: - An empty reply to a consent question

    @Test("the first empty reply to a consent question asks again, shorter")
    func firstEmptyConsentReplyRepromptsOnce() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-empty-1")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        await Self.emptyReply(sp)
        #expect(await Self.waitForFrame(sp, at: 2) {
            ($0 as? TTSTextFrame)?.chunk.text == ConfirmationGate.consentReprompt
        })
        #expect(answers.all.isEmpty, "a re-ask is not an answer")

        await Self.reply(sp, "yes allow it")
        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.outcome == .answered(.allow))
    }

    @Test("the second empty reply gives up on the voice and says so")
    func secondEmptyConsentReplyLetsGo() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-empty-2")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        await Self.emptyReply(sp)
        await Self.waitForFrame(sp, at: 2) {
            ($0 as? TTSTextFrame)?.chunk.text == ConfirmationGate.consentReprompt
        }
        await Self.emptyReply(sp)

        await Self.waitFor { answers.all.count == 1 }
        #expect(answers.all.first?.consentID == "req-empty-2")
        guard case let .unanswered(reason) = answers.all.first?.outcome else {
            Issue.record("expected unanswered, got \(String(describing: answers.all.first?.outcome))")
            return
        }
        #expect(!reason.isEmpty)
        let spoken = await sp.frames(at: 2).compactMap { ($0 as? TTSTextFrame)?.chunk.text }
        #expect(spoken.filter { $0 == ConfirmationGate.consentReprompt }.count == 1)
    }

    // MARK: - A resolved question stops asking

    /// The gate's own prompts are the half of that no broker can reach: "Shall I go ahead? Say yes go ahead,
    /// or no stop." is spoken through the pipeline, and once the answer has landed the rest of it is Canvas
    /// talking to nobody. The assertion is deliberately about the RELATIONSHIP between the two frames rather
    /// than about a literal owner string: the frame that cuts must name the same owner as the frame that
    /// spoke, or the cut reaches either nothing or the wrong thing.
    private static func speechOwners(_ frames: [any Frame]) -> (spoken: [String?], cancelled: [String]) {
        (frames.compactMap { ($0 as? TTSTextFrame).map(\.owner) },
         frames.compactMap { ($0 as? SpeechCancelFrame)?.owner })
    }

    @Test("a cancelled confirmation stops its own prompt, naming the owner that spoke it")
    func cancelCutsTheSpokenPrompt() async {
        let (sp, _, _, _) = await Self.rig(decision: .cancel)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        await Self.reply(sp, "no, forget it")

        await Self.waitForFrame(sp, at: 2) { $0 is SpeechCancelFrame }
        let (spoken, cancelled) = Self.speechOwners(await sp.frames(at: 2))
        #expect(cancelled.count == 1)
        #expect(spoken.first ?? nil != nil, "a prompt nobody owns can never be cut")
        #expect(cancelled.first == (spoken.first ?? nil))
    }

    @Test("a confirmed dispatch stops its own prompt too, before the acknowledgement")
    func confirmCutsTheSpokenPrompt() async {
        let (sp, _, _, dispatcher) = await Self.rig(decision: .confirm)

        await Self.open(sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }
        await Self.reply(sp, "yes, go ahead")

        await Self.waitFor { !dispatcher.briefs.isEmpty }
        await Self.waitForFrame(sp, at: 2) { $0 is SpeechCancelFrame }
        let frames = await sp.frames(at: 2)
        let (spoken, cancelled) = Self.speechOwners(frames)
        #expect(cancelled.first == (spoken.first ?? nil))

        // Order matters: the prompt goes quiet as part of resolving, not after a round trip through the dispatcher.
        let cancelIndex = frames.firstIndex { $0 is SpeechCancelFrame } ?? Int.max
        let dispatchIndex = frames.firstIndex { $0 is DispatchFrame } ?? Int.max
        #expect(cancelIndex < dispatchIndex)
    }

    @Test("an expired confirmation stops asking rather than reading out the rest")
    func timeoutCutsTheSpokenPrompt() async {
        let (sp, _, _, _) = await Self.rig(sleep: Self.immediateSleep)

        await Self.open(sp)

        await Self.waitForFrame(sp, at: 2) { $0 is SpeechCancelFrame }
        let (_, cancelled) = Self.speechOwners(await sp.frames(at: 2))
        #expect(cancelled.count == 1)
    }

    /// The consent question's owner is its CONSENT ID — what every other surface that answers it cuts its speech by.
    @Test("a consent question is spoken under its consent id, and cut under the same one")
    func consentQuestionIsOwnedByItsID() async {
        let (sp, answers, _) = await Self.consentRig(reading: .answer(.allow))
        await Self.askConsent(sp, consentID: "req-7")
        await Self.waitForFrame(sp, at: 2) { $0 is TTSTextFrame }

        let (spoken, _) = Self.speechOwners(await sp.frames(at: 2))
        #expect(spoken.first == "req-7")

        await Self.reply(sp, "yeah go on")
        await Self.waitFor { answers.all.count == 1 }

        await Self.waitForFrame(sp, at: 2) { $0 is SpeechCancelFrame }
        let (_, cancelled) = Self.speechOwners(await sp.frames(at: 2))
        #expect(cancelled == ["req-7"])
    }

    /// What `ASRProcessor` actually produces for a whitespace-only confirmed transcript: this pair, and no
    /// `TranscriptionFrame` at all (plan §3.4b).
    private static func emptyReply(_ sp: ScriptedPipeline) async {
        await sp.push(UserStoppedSpeakingFrame(reason: .silence))
        await sp.push(OutcomeFrame(outcome: .idle))
        await sp.push(StateFrame(state: .listening))
    }

    // MARK: - The comprehension check

    /// The rig, with the check wired.
    private static func checkRig(
        trigger: ComprehensionTrigger = .none,
        triggerError: Error? = nil,
        grades: [ComprehensionGrade] = [.passed],
        graderError: Error? = nil,
        mergeEnabled: Bool = true,
        implementEnabled: Bool = true,
        evidence: String = "we agreed to land the retry branch",
        prior: ComprehensionCheck.Prior? = nil,
        policy: DispatchPolicy = .confirmEverything,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = neverSleep
    ) async -> (
        sp: ScriptedPipeline,
        dispatcher: FakeDispatcher,
        trigger: FakeComprehensionTrigger,
        grader: FakeComprehensionGrader,
        signals: SignalBox,
        traces: GateTraceBox
    ) {
        let controller = InterruptionController()
        let dispatcher = FakeDispatcher()
        let triggerSeam = FakeComprehensionTrigger(verdict: trigger, errorToThrow: triggerError)
        let grader = FakeComprehensionGrader(grades: grades, errorToThrow: graderError)
        let signals = SignalBox()
        let traces = GateTraceBox()
        let gate = ConfirmationGate(
            classifier: FakeClassifier(decision: .confirm),
            policy: policy,
            timeoutSeconds: 0,
            comprehensionTrigger: triggerSeam,
            comprehensionGrader: grader,
            renderRouter: GatedGapRouter(mergeEnabled: mergeEnabled,
                                         implementEnabled: implementEnabled,
                                         trace: { traces.note($0) }),
            comprehensionEvidence: { evidence },
            comprehensionPrior: { prior },
            recordSignal: { signal, anchor in signals.note(signal, anchor) },
            sessionID: "sess-check",
            comprehensionTimeoutSeconds: 0,
            trace: { traces.note($0) },
            sleep: sleep
        )
        let sink = DispatchSink(dispatcher: dispatcher)
        let sp = await ScriptedPipeline.make(
            [controller, gate, PassThroughProcessor(), sink, ScriptedTTS()],
            names: ["controller", "gate", "gateOut", "sink", "tts"]
        )
        return (sp, dispatcher, triggerSeam, grader, signals, traces)
    }

    /// Every `TTSTextFrame` the gate has spoken, in order.
    private static func spoken(_ frames: [any Frame]) -> [String] {
        frames.compactMap { ($0 as? TTSTextFrame)?.chunk.text }
    }

    /// The prediction the reader committed to on the board reaches the trigger, and a board with none changes
    /// nothing.
    @Test("the board's last guess reaches the trigger as the person's prior")
    func thePriorReachesTheTrigger() async {
        let prior = ComprehensionCheck.Prior(question: "What share actually has it?",
                                             choice: "About 1 in 2", correct: false)
        let r = await Self.checkRig(trigger: .none, prior: prior)

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { await r.trigger.calls.count == 1 }
        #expect(await r.trigger.calls.first?.prior == prior)
    }

    @Test("a board nobody has guessed on asks the trigger with no prior")
    func noGuessNoPrior() async {
        let r = await Self.checkRig(trigger: .none)

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { await r.trigger.calls.count == 1 }
        #expect(await r.trigger.calls.first?.prior == nil)
    }

    /// The ticket's own named failure: a zero-mutation assertion that passes because nothing happened at all
    /// proves nothing.
    @Test("a merge check asks, grades and releases")
    func aMergeCheckReleasesAndMutatesNothing() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"])
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")

        // Confirmed, and STILL not sent: the check sits between the yes and the brief leaving.
        await Self.waitFor { await r.trigger.calls.count == 1 }
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "it retries the upload three times with backoff")
        await Self.waitFor { r.dispatcher.briefs == ["merge the retry PR"] }

        #expect(r.dispatcher.briefs == ["merge the retry PR"])
        #expect(await r.grader.calls.count == 1)
        #expect(await r.grader.calls.first?.reply == "it retries the upload three times with backoff")
        // The evidence the question was built from is what the answer is graded against — not the brief
        // alone, which is an instruction to do the thing, not an account of what it does.
        #expect(await r.grader.calls.first?.evidence == "we agreed to land the retry branch")

        #expect(r.signals.all.map(\.signal) == [.answered(correctly: true)])
        #expect(r.signals.all.first?.anchor == .topic("merge the retry PR"))
        #expect(r.traces.lines.contains { $0.contains("channel=voice") && $0.contains("gap=merge") })
    }

    @Test("an implement check says why it is asking, asks both questions, and grades each")
    func anImplementCheckAsksTwoQuestions() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .implement, questions: ["What are we building?", "What breaks if it is wrong?"]),
            grades: [.passed, .passed]
        )

        await Self.open(r.sp, brief: "implement the plan we just went through")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")

        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What are we building?") } ?? false
        }
        let first = Self.spoken(await r.sp.frames(at: 2)).last { $0.contains("What are we building?") }
        #expect(first?.contains(ComprehensionCheck.preamble(for: .implement)) == true,
                "the ruling's own sentence, before the first question")

        await Self.reply(r.sp, "the retry wrapper around Uploader dot send")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What breaks if it is wrong?") } ?? false
        }
        let second = Self.spoken(await r.sp.frames(at: 2)).last { $0.contains("What breaks if it is wrong?") }
        #expect(second?.contains(ComprehensionCheck.preamble(for: .implement)) == false,
                "the preamble was already promised; saying it twice in fifteen seconds is noise")
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")

        await Self.reply(r.sp, "uploads would retry forever and hammer the server")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs == ["implement the plan we just went through"])
        #expect(await r.grader.calls.count == 2)
        #expect(r.signals.all.map(\.signal) == [.answered(correctly: true), .answered(correctly: true)])
    }

    /// A failing grade is put back once, and a second failure holds.
    @Test("a failing grade is put back once, and a second failure holds the dispatch")
    func aSecondFailedGradeHoldsTheDispatch() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            grades: [.failed(missing: "that it drops the cache"),
                     .failed(missing: "that it drops the cache")]
        )

        await Self.open(r.sp, brief: "merge the cache PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "it changes the uploader")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("You didn't mention that it drops the cache") } ?? false
        }
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")

        await Self.reply(r.sp, "no, you're right, I missed that")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text) == ComprehensionCheck.heldSentence
        }
        await Self.waitForFrame(r.sp, at: 2) { ($0 as? OutcomeFrame)?.outcome.isAbandoned == true }

        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        #expect(r.signals.all.map(\.signal) == [.answered(correctly: false), .answered(correctly: false)])
    }

    /// The person's judgement wins, and the dispute is the row worth keeping.
    @Test("a disputed grade releases the dispatch and records the correction")
    func aDisputedGradeReleasesAndRecordsACorrection() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            grades: [.failed(missing: "which branch it lands on"), .disputed]
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "it retries uploads, onto develop")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("which branch it lands on") } ?? false
        }

        await Self.reply(r.sp, "no, that's right — I did say develop")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs == ["merge the retry PR"])
        #expect(r.signals.all.map(\.signal)
                == [.answered(correctly: false), .corrected(what: "which branch it lands on")],
                "the dispute is evidence about the grader, not about the person")
    }

    /// **A dispute is only a dispute after a miss.** The grader's rubric says `disputed` is reachable only on
    /// the re-ask — "ONLY when the question puts a missing phrase back to them" — and until now no code
    /// checked it, so a grader that answered `disputed` on the FIRST reply released the dispatch on a rubric
    /// line rather than on a mechanism.
    @Test("a disputed grade on the first answer does not mint — the miss goes back once first")
    func aFirstAnswerDisputeDoesNotMint() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            grades: [.disputed, .passed]
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "no, that's right")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text) == ComprehensionCheck.unheardQuestion
        }
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        #expect(r.signals.all.map(\.signal) == [.answered(correctly: false)],
                "an answer that did not pass, not a correction of the grader")

        // And the re-ask still works: the second answer passes and the work goes, so this holds nothing
        // hostage — it costs one question.
        await Self.reply(r.sp, "it retries the upload three times with backoff")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }
        #expect(r.dispatcher.briefs == ["merge the retry PR"])
    }

    /// The door a dispute has is the re-ask, and after the generic re-ask it is open exactly as it is after a
    /// named one.
    @Test("a disputed grade after the generic re-ask mints and records the correction")
    func aDisputeAfterTheGenericReAskMints() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            grades: [.disputed, .disputed]
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "no, that's right")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text) == ComprehensionCheck.unheardQuestion
        }

        await Self.reply(r.sp, "I did say it — it retries the upload")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs == ["merge the retry PR"])
        #expect(r.signals.all.map(\.signal)
                == [.answered(correctly: false), .corrected(what: ComprehensionCheck.unheardQuestion)],
                "the row names the question we put back, since the grader named nothing itself")
    }

    /// The opposite of the irreversibility floor's rule, and deliberately so: this seam sits BEHIND the
    /// confirmation, which already guarded the action, so a trigger that cannot answer must not hold work
    /// hostage to Canvas's own outage.
    @Test("a trigger that throws means no check, the dispatch goes, and the failure is traced")
    func aThrownTriggerMeansNoCheck() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            triggerError: StubError()
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs == ["merge the retry PR"] }

        #expect(await r.grader.calls.isEmpty, "nothing was asked, so nothing can be graded")
        #expect(r.signals.all.isEmpty)
        #expect(r.traces.lines.contains { $0.contains("comprehension trigger failed") },
                "a check that stopped firing must be visible as a failure, not as an absence")
    }

    /// The mirror rule, and the mirror reason: by now a question HAS been asked out loud, so releasing on a
    /// classification failure would mean the check visibly ran and invisibly did nothing.
    @Test("a grader that throws holds the dispatch and says so out loud")
    func aThrownGraderHoldsAndSaysSo() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            graderError: StubError()
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.reply(r.sp, "it retries the upload")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text) == ComprehensionCheck.couldNotCheckSentence
        }

        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        let failures = Self.outcomes(await r.sp.frames(at: 2)).filter {
            if case .failed = $0 { return true } else { return false }
        }
        #expect(failures.count == 1, "the failure is reported, not swallowed")
    }

    /// A switched-off check is a gap with no channel — read in the router, which is the one place the two
    /// settings are consulted.
    @Test("with the merge check switched off, the gap gets no channel and the work goes")
    func aSwitchedOffCheckDoesNotAsk() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            mergeEnabled: false
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs == ["merge the retry PR"] }

        #expect(await r.grader.calls.isEmpty)
        #expect(r.traces.lines.contains { $0.contains("channel=none") && $0.contains("gap=merge") },
                "a switched-off gap traces as none rather than not at all")
    }

    /// `.agentDecides` stops the yes/no question.
    @Test("under agentDecides the check runs before the unasked release, and the dispatch stays unasked")
    func agentDecidesStillRunsTheCheck() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"]),
            policy: .agentDecides
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }
        #expect(await r.sp.frames(at: 2).contains { $0 is ConfirmationRequestFrame } == false,
                "no yes/no question was asked — that is what the policy switched off")
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")

        await Self.reply(r.sp, "it retries the upload three times")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        let dispatched = Self.dispatchFrames(await r.sp.frames(at: 3))
        #expect(dispatched.count == 1)
        #expect(dispatched.first?.askedFirst == false,
                "\"did you agree to this\" and \"do you know what it does\" are different facts")
    }

    /// The gate header's rule, applied to the new box: an empty transcript is UNHEARD — the pair is consumed,
    /// the question stays open, and the original clock keeps running.
    @Test("an empty transcription while a comprehension question is open is unheard, not an answer")
    func anEmptyTranscriptDoesNotAnswerAComprehensionQuestion() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"])
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await Self.emptyReply(r.sp)
        await r.sp.settle()
        #expect(await r.grader.calls.isEmpty, "nothing was made out, so nothing was graded")
        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        #expect(r.signals.all.isEmpty, "an unheard reply is not a wrong answer")

        // And the question is still open, so a real answer still lands.
        await Self.reply(r.sp, "it retries the upload three times")
        await Self.waitFor { r.dispatcher.briefs == ["merge the retry PR"] }
        #expect(r.dispatcher.briefs == ["merge the retry PR"])
    }

    /// The epoch discards the box, and with it the decided dispatch it was holding.
    @Test("an interruption discards a held comprehension check, and the dispatch with it")
    func interruptionDiscardsAHeldCheck() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"])
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await r.sp.run(.interrupt)
        await Self.reply(r.sp, "it retries the upload three times")
        await r.sp.settle()

        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
    }

    /// A trigger that fires and writes nothing to ask would hold work behind a question that does not exist —
    /// the one failure a person could not talk their way out of.
    @Test("a trigger that names a gap but writes no question does not hold the work")
    func aGapWithNoQuestionDoesNotHold() async {
        let r = await Self.checkRig(trigger: .check(gap: .merge, questions: ["   "]))

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs == ["merge the retry PR"] }
        #expect(await r.grader.calls.isEmpty)
    }

    /// The common, correct answer: most briefs are neither a merge nor a plan already discussed, and a check
    /// on those would be the always-on loop this ticket's M5 scope excludes.
    @Test("a brief that is neither trigger goes straight out, unasked and ungraded")
    func noTriggerMeansNoCheck() async {
        let r = await Self.checkRig(trigger: .none)

        await Self.open(r.sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs == ["add a retry to the upload path"] }

        #expect(await r.grader.calls.isEmpty)
        #expect(r.signals.all.isEmpty)
    }

    // MARK: -: the person can end this too, and nothing is held

    /// 's person's half: a person who stops rather than answering a held comprehension question — the same
    /// shape a document ending in recall questions, then a hang-up, would produce — has the check discarded
    /// by the interruption path (`interrupted(push:)`, above), which clears `pending` without grading
    /// anything.
    @Test("stopping mid comprehension check holds no gate and records nothing")
    func stoppingDiscardsAPendingCheckWithNoSignal() async {
        let r = await Self.checkRig(
            trigger: .check(gap: .merge, questions: ["What does this change do?"])
        )

        await Self.open(r.sp, brief: "merge the retry PR")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does this change do?") } ?? false
        }

        await r.sp.run(.interrupt)
        await r.sp.settle()

        #expect(r.dispatcher.briefs.count == 1, "19ac8911: the brief is minted before the comprehension check, never held behind it")
        #expect(r.signals.all.isEmpty, "a gate nobody answered records no grade, wrong or otherwise")
    }

    /// The version of this test that stood here asserted nothing a document could have changed.
    @Test("the questions a check asks come only from the trigger, never from anything document-shaped in the evidence")
    func questionsAskedComeOnlyFromTheTrigger() async {
        let recallShapedEvidence = "we agreed to land the retry branch. "
            + "Quick check: what handles retries, and what happens after the third failure?"
        let r = await Self.checkRig(
            trigger: .check(gap: .implement, questions: [
                "What does the retry loop back off on?",
                "What happens after the third failure?",
            ]),
            grades: [.passed, .passed],
            evidence: recallShapedEvidence
        )

        await Self.open(r.sp, brief: "implement the retry loop we just discussed")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What does the retry loop back off on?") } ?? false
        }
        await Self.reply(r.sp, "it doubles the delay")
        await Self.waitForFrame(r.sp, at: 2) {
            (($0 as? TTSTextFrame)?.chunk.text).map { $0.contains("What happens after the third failure?") } ?? false
        }
        await Self.reply(r.sp, "it stops retrying and surfaces the error")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(await r.grader.calls.map(\.question) == [
            "What does the retry loop back off on?",
            "What happens after the third failure?",
        ], "exactly the trigger's own questions, verbatim — nothing drawn from the evidence string")
        #expect(await r.grader.calls.allSatisfy { $0.evidence == recallShapedEvidence },
                "the evidence a reply is graded against is the gate's own closure, never re-derived from a document")
    }

    // MARK: - The drawn plan rides with "implement it"

    private static func planRig(
        _ plan: DrawnPlan?, traces: GateTraceBox
    ) async -> (sp: ScriptedPipeline, dispatcher: FakeDispatcher) {
        let controller = InterruptionController()
        let classifier = FakeClassifier(decision: .confirm, errorToThrow: nil)
        let dispatcher = FakeDispatcher()
        let gate = ConfirmationGate(
            classifier: classifier,
            timeoutSeconds: 0,
            sketchPlan: { plan },
            trace: { traces.note($0) },
            sleep: neverSleep
        )
        let sink = DispatchSink(dispatcher: dispatcher)
        let sp = await ScriptedPipeline.make(
            [controller, gate, sink, ScriptedTTS()],
            names: ["controller", "gate", "sink", "tts"]
        )
        return (sp, dispatcher)
    }

    private static func openChange(_ sp: ScriptedPipeline, brief: String) async {
        await sp.push(ToolCallFrame(name: VoiceTool.sendToSession.name,
                                    input: ["brief": brief, VoiceTool.intentKey: "change"]))
    }

    private static let threeNodePlan = DrawnPlan(nodes: [
        .init(id: "paste", label: "accept images", details: ["the paste handler"]),
        .init(id: "classify", label: "classify the image", details: ["PasteClassifier.swift"],
              dependsOn: ["accept images"]),
        .init(id: "show", label: "show it on the island", dependsOn: ["classify the image"]),
    ])

    /// A current board can inform the harness, but cannot silently become the task.
    @Test("a change dispatch preserves the brief and captures the drawn plan as screen context")
    func planIsCapturedAsScreenContext() async {
        let traces = GateTraceBox()
        let r = await Self.planRig(Self.threeNodePlan, traces: traces)

        await Self.openChange(r.sp, brief: "implement the plan on the whiteboard")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs.first == "implement the plan on the whiteboard")
        #expect(traces.lines.contains("gate: screen context: 3 node(s) captured"))
    }

    @Test("an empty whiteboard adds no heading — the brief is what the model wrote")
    func noNodesNoHeading() async {
        let traces = GateTraceBox()
        let r = await Self.planRig(DrawnPlan(nodes: []), traces: traces)

        await Self.openChange(r.sp, brief: "add a retry to the upload path")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs.first == "add a retry to the upload path")
        #expect(!(r.dispatcher.briefs.first?.contains(DrawnPlan.heading) ?? true))
        #expect(!traces.lines.contains { $0.hasPrefix("gate: plan:") })
    }

    /// A question is not "implement it".
    @Test("a read dispatch carries no plan, however full the whiteboard is")
    func readCarriesNoPlan() async {
        let traces = GateTraceBox()
        let r = await Self.planRig(Self.threeNodePlan, traces: traces)

        await Self.open(r.sp, brief: "how does the paste path work today")
        await Self.waitForFrame(r.sp, at: 2) { $0 is ConfirmationRequestFrame }
        await Self.reply(r.sp, "yes go ahead")
        await Self.waitFor { r.dispatcher.briefs.count == 1 }

        #expect(r.dispatcher.briefs.first == "how does the paste path work today")
    }
}

// MARK: - Doubles

/// Records what it was asked, so a test can assert the trigger was consulted as well as obeyed.
private actor FakeComprehensionTrigger: ComprehensionTriggering {
    private let verdict: ComprehensionTrigger
    private let errorToThrow: Error?
    private(set) var calls: [(brief: String, evidence: String, prior: ComprehensionCheck.Prior?)] = []

    init(verdict: ComprehensionTrigger = .none, errorToThrow: Error? = nil) {
        self.verdict = verdict
        self.errorToThrow = errorToThrow
    }

    func check(brief: String, evidence: String,
               prior: ComprehensionCheck.Prior?) async throws -> ComprehensionTrigger {
        calls.append((brief, evidence, prior))
        if let errorToThrow { throw errorToThrow }
        return verdict
    }
}

/// One grade per call, in order; the last one repeats.
private actor FakeComprehensionGrader: ComprehensionGrading {
    private var grades: [ComprehensionGrade]
    private let errorToThrow: Error?
    private(set) var calls: [(brief: String, question: String, evidence: String, reply: String)] = []

    init(grades: [ComprehensionGrade], errorToThrow: Error? = nil) {
        self.grades = grades.isEmpty ? [.passed] : grades
        self.errorToThrow = errorToThrow
    }

    func grade(brief: String, question: String, evidence: String,
               reply: String) async throws -> ComprehensionGrade {
        calls.append((brief, question, evidence, reply))
        if let errorToThrow { throw errorToThrow }
        return grades.count > 1 ? grades.removeFirst() : grades[0]
    }
}

/// Collects the signals the gate wrote, from outside the pipeline actor.
private final class SignalBox: @unchecked Sendable {
    struct Entry: Sendable {
        let signal: ComprehensionSignal
        let anchor: Anchor
    }
    private let lock = NSLock()
    private var _all: [Entry] = []
    var all: [Entry] { lock.lock(); defer { lock.unlock() }; return _all }
    func note(_ signal: ComprehensionSignal, _ anchor: Anchor) {
        lock.lock(); _all.append(Entry(signal: signal, anchor: anchor)); lock.unlock()
    }
}

/// The gate's and the router's trace lines, in order.
private final class GateTraceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _lines: [String] = []
    var lines: [String] { lock.lock(); defer { lock.unlock() }; return _lines }
    func note(_ line: String) { lock.lock(); _lines.append(line); lock.unlock() }
}
