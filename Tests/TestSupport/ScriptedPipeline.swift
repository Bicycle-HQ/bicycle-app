// Debug only: `TestSupport` is a plain target, so release builds compile it, and `@testable import` fails there.
#if DEBUG
import Foundation
@testable import Base
@testable import Runtime

// The pipeline test rig. It records per node, not only at the tail, so a dead mid-chain node shows as a number.

// MARK: - The script

/// The event vocabulary.
enum Event: Sendable {
    /// One buffer of microphone audio.
    case audio
    /// A live (display-only) partial from the ASR.
    case partial(String)
    /// The VAD's verdict for one buffer. `true` = speech.
    case voiceActivity(Bool)
    /// The user stopped speaking — the turn boundary.
    case turnEnd
    /// The model finished its reply.
    case llmEnd
    /// A chunk of speech reaches the speaker; the speaker announces `TTSStartedFrame` upstream, so the script injects the cause.
    case ttsStart
    /// The user's answer to a confirmation request — a final transcript.
    case confirm(String)
    /// A barge-in.
    case interrupt
    /// Teardown.
    case stop
    /// A non-fatal error (the ASR failed one utterance).
    case error(String)
    /// Move the fake clock.
    case advanceClock(TimeInterval)
}

/// A frame a test can recognise by identity; only the script produces one.
struct ProbeFrame: Frame, Equatable {
    let id: Int
    init(_ id: Int) { self.id = id }
}

/// The fake clock. Not `Date`-based, so no test waits for real time.
actor ScriptedClock {
    private(set) var now: TimeInterval = 0
    func advance(_ interval: TimeInterval) { now += interval }
}

// MARK: - The tap

/// Wraps one processor and records everything the node hands it; a wrapper keeps the chain length unchanged.
actor TappedProcessor: FrameProcessor {
    let name: String
    private let inner: (any FrameProcessor)?

    private(set) var frames: [any Frame] = []
    private(set) var interruptions = 0

    init(name: String, wrapping inner: (any FrameProcessor)? = nil) {
        self.name = name
        self.inner = inner
    }

    var types: [String] { frames.map { String(describing: type(of: $0)) } }
    var probeIDs: [Int] { frames.compactMap { ($0 as? ProbeFrame)?.id } }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        frames.append(frame)
        guard let inner else { return .pass }
        return await inner.process(frame, push: push)
    }

    func interrupted(push: Push) async {
        interruptions += 1
        await inner?.interrupted(push: push)
    }

    func interrupted(reason: InterruptionReason, push: Push) async {
        interruptions += 1
        await inner?.interrupted(reason: reason, push: push)
    }
}

// MARK: - Fakes

/// Forwards everything. The stand-in for a processor Q4–Q11 has not written yet.
actor PassThroughProcessor: FrameProcessor {
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }
}

/// Raises a system frame from mid-chain, once.
actor ScriptedRaiser: FrameProcessor {
    private let raised: any SystemFrame
    private let trigger: (any Frame) -> Bool
    private var hasRaised = false
    private(set) var raiseCount = 0

    init(
        raise: any SystemFrame = StartInterruptionFrame(reason: .bargeIn),
        on trigger: @escaping @Sendable (any Frame) -> Bool = { $0 is ProbeFrame }
    ) {
        self.raised = raise
        self.trigger = trigger
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard !hasRaised, trigger(frame) else { return .pass }
        hasRaised = true
        raiseCount += 1
        await push(raised)
        return .consumed
    }
}

/// Parks inside `process` until released, once.
/// It must park on an `await`: a semaphore or lock would hold the actor's executor and deadlock the head back-edge.
actor ParkingProcessor: FrameProcessor {
    private let parkOn: @Sendable (any Frame) -> Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private var hasParked = false
    private(set) var isParked = false
    private(set) var resumedFrames: [Int] = []

    init(parkOn: @escaping @Sendable (any Frame) -> Bool = { $0 is ProbeFrame }) {
        self.parkOn = parkOn
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard !hasParked, parkOn(frame) else { return .pass }
        hasParked = true
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.isParked = true
        }
        if let probe = frame as? ProbeFrame { resumedFrames.append(probe.id) }
        return .pass
    }

    func release() {
        isParked = false
        continuation?.resume()
        continuation = nil
    }
}

/// Records side effects after its own interruption, tagged with whether the interruption had already happened.
actor SideEffectingProcessor: FrameProcessor {
    /// `(what, wasAfterInterruption)`.
    private(set) var effects: [(String, Bool)] = []
    private(set) var wasInterrupted = false

    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var isParked = false
    private var hasParked = false

    /// Parks on an `await`; see `ParkingProcessor`.
    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard let probe = frame as? ProbeFrame else { return .pass }
        if !hasParked {
            hasParked = true
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                self.isParked = true
            }
        }
        // On the parked delivery this runs after `interrupted(push:)` reset the processor.
        effects.append(("speak(\(probe.id))", wasInterrupted))
        return .pass
    }

    func interrupted(push: Push) async {
        wasInterrupted = true
        effects.append(("reset", true))
    }

    func release() {
        isParked = false
        continuation?.resume()
        continuation = nil
    }

    var effectsAfterInterruption: [String] {
        effects.filter { $0.1 }.map { $0.0 }
    }
}

/// Raises a system frame from `interrupted(push:)`, whose raise the node defers. Once, or head reinjection loops.
actor LateRaiser: FrameProcessor {
    private var hasRaised = false

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition { .pass }

    func interrupted(push: Push) async {
        guard !hasRaised else { return }
        hasRaised = true
        await push(ErrorFrame(message: "raised from a reset", fatal: false))
    }
}

/// Emits a `StateFrame`, the UI's only input.
actor StateEmittingProcessor: FrameProcessor {
    private let state: ConversationState
    init(_ state: ConversationState) { self.state = state }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        guard frame is ProbeFrame else { return .pass }
        await push(StateFrame(state: state))
        return .pass
    }
}

/// The speaker's shape: a chunk arrives downstream and the three TTS frames go back upstream with this turn's epoch.
actor FakeSpeaker: FrameProcessor {
    private(set) var spoken: [String] = []

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        if let text = frame as? TTSTextFrame {
            spoken.append(text.chunk.text)
            await push(TTSStartedFrame(), .upstream)
            await push(SpokenTextFrame(text: text.chunk.text), .upstream)
            return .consumed
        }
        if frame is LLMResponseEndFrame {
            await push(TTSStoppedFrame(), .upstream)
            return .pass
        }
        return .pass
    }
}

// MARK: - The rig

/// Feeds an `[Event]` script through a real `Pipeline` with fake services, recording every frame at every node.
actor ScriptedPipeline {
    // `nonisolated`: an actor's `let` is synchronously readable only in its own module.
    nonisolated let pipeline: Pipeline
    let clock = ScriptedClock()
    /// One per caller-supplied processor, in chain order. Index 0 is the head.
    let taps: [TappedProcessor]

    /// Per node, how many times `interrupted` ran. A stopped node refuses interruptions.
    func interruptionCounts() async -> [Int] {
        var out: [Int] = []
        for tap in taps { out.append(await tap.interruptions) }
        return out
    }

    private init(pipeline: Pipeline, taps: [TappedProcessor]) {
        self.pipeline = pipeline
        self.taps = taps
    }

    /// `make`, not `init`: linking the chain is `async` and the taps must exist first.
    static func make(_ processors: [any FrameProcessor], names: [String]? = nil) async -> ScriptedPipeline {
        let taps = processors.enumerated().map { index, processor in
            TappedProcessor(name: names?[index] ?? "N\(index)", wrapping: processor)
        }
        let pipeline = await Pipeline(processors: taps as [any FrameProcessor])
        await pipeline.start()
        return ScriptedPipeline(pipeline: pipeline, taps: taps)
    }

    /// Five pass-through nodes.
    static func passThrough(_ count: Int = 5) async -> ScriptedPipeline {
        await make((0..<count).map { _ in PassThroughProcessor() })
    }

    var head: TappedProcessor { taps[0] }
    var tail: TappedProcessor { taps[taps.count - 1] }

    /// The epoch of every node, head first, including the `Pipeline`'s terminal state sink.
    func epochs() async -> [Int] { await pipeline.nodeEpochs() }

    func frames(at index: Int) async -> [any Frame] { await taps[index].frames }
    func types(at index: Int) async -> [String] { await taps[index].types }
    func probeIDs(at index: Int) async -> [Int] { await taps[index].probeIDs }

    /// What every node saw, as type names.
    func allTypes() async -> [[String]] {
        var rows: [[String]] = []
        for tap in taps { rows.append(await tap.types) }
        return rows
    }

    func allProbeIDs() async -> [[Int]] {
        var rows: [[Int]] = []
        for tap in taps { rows.append(await tap.probeIDs) }
        return rows
    }

    func push(_ frame: any Frame) async {
        await pipeline.push(frame)
        await settle()
    }

    func run(_ script: [Event]) async {
        for event in script { await run(event) }
    }

    func run(_ event: Event) async {
        switch event {
        case .audio:
            await pipeline.push(AudioFrame(audio: CapturedAudio(
                samples: [Float](repeating: 0.01, count: 160), sampleRate: 16_000
            )))
        case .partial(let text):
            await pipeline.push(InterimTranscriptionFrame(text: text))
        case .voiceActivity(let isSpeech):
            await pipeline.push(VoiceActivityFrame(
                probability: isSpeech ? 0.9 : 0.05, isAboveThreshold: isSpeech
            ))
        case .turnEnd:
            await pipeline.push(UserStoppedSpeakingFrame(reason: .silence))
        case .llmEnd:
            await pipeline.push(LLMResponseEndFrame(stopReason: nil))
        case .ttsStart:
            await pipeline.push(TTSTextFrame(chunk: SpeechChunk(text: "hello", isMidSentence: false)))
        case .confirm(let text):
            await pipeline.push(TranscriptionFrame(text: text))
        case .interrupt:
            await pipeline.interrupt(reason: .bargeIn)
        case .stop:
            await pipeline.stop()
        case .error(let message):
            await pipeline.push(ErrorFrame(message: message, fatal: false))
        case .advanceClock(let interval):
            await clock.advance(interval)
        }
        await settle()
    }

    /// Wait until the chain stops moving, bounded.
    /// The frame and interruption total must hold for `stablePolls` reads and at least a per-node floor must pass.
    /// Prefer `waitUntil { … }` on the exact condition; `settle()` is for short single-effect chains.
    private static let stablePolls = 4
    private static let pollInterval: UInt64 = 1_000_000          // 1 ms
    private static let perNodeFloor: TimeInterval = 0.002

    func settle(timeout: TimeInterval = 2) async {
        let minimumElapsed = Double(taps.count) * Self.perNodeFloor
        let start = Date()
        let deadline = start.addingTimeInterval(timeout)
        var previous = -1
        var stable = 0

        while Date() < deadline {
            var total = 0
            for tap in taps {
                total += await tap.frames.count
                // Interruptions move no frame count.
                total += await tap.interruptions
            }

            if total == previous {
                stable += 1
                if stable >= Self.stablePolls,
                   Date().timeIntervalSince(start) >= minimumElapsed {
                    return
                }
            } else {
                stable = 0
                previous = total
            }
            try? await Task.sleep(nanoseconds: Self.pollInterval)
        }
    }
}

// MARK: - Shared waiting

/// Poll until a condition holds, or give up. The caller asserts.
@discardableResult
func waitUntil(_ seconds: TimeInterval = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(nanoseconds: 500_000)
    }
    return await condition()
}

/// Run `operation` and report whether it finished, so a hung `stop()` fails instead of hanging.
func finishes(within seconds: TimeInterval, _ operation: @escaping @Sendable () async -> Void) async -> Bool {
    let flag = CompletionFlag()
    Task {
        await operation()
        await flag.signal()
    }
    await waitUntil(seconds) { await flag.isSet }
    return await flag.isSet
}

actor CompletionFlag {
    private(set) var isSet = false
    func signal() { isSet = true }
}
#endif
