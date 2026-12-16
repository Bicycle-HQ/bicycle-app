import AVFoundation
import Base
import Runtime
import Perceive
import Stage
import EchoKit
import FluidAudio
import Foundation

// Barge-in latency over a fixed reply on the speakers, timed from the first above-threshold VAD frame; no LLM so only the acoustic path varies.

struct BargeInConfig {
    enum Model: String { case eou, parakeet }

    var model: Model = .eou
    var reply: String = BargeInConfig.defaultReply
    var attempts = 3
    var levelWindow = 10
    /// Defaults to the app's own choice; `CANVAS_AEC` overrides, `--aec` overrides that.
    var aec: EchoCancellerChoice = EchoCancellerChoice.resolve(
        setting: VoiceTuningStore().load().echoCanceller)

    static let defaultReply = """
        Right, let me take that from the top. The repository has three long-lived \
        branches at the moment, and the one you are asking about is the middle one. \
        It began as a spike, then it picked up the speech work, and then it picked \
        up the canvas work as well, which is why it is now considerably larger than \
        either of the others. If you want the short version, the answer is that the \
        merge is safe but the ordering matters. If you want the long version, I can \
        walk you through each of the seven commits in turn, starting with the one \
        that moved the interruption controller, then the one that split the speech \
        queue, and then the four that follow from those two. There is also a fifth \
        consideration about the model files, which are ignored by git and therefore \
        never travel with a branch at all.
        """

    static let usage = """
        VoiceCheck bargein — barge-in on the built-in speakers, measured (VOI-90).

          swift run VoiceCheck bargein [options]

        Options:
          --model eou|parakeet   Streaming recogniser (default: eou)
          --attempts N           How many replies to play (default: 3)
          --reply <text>         Override the fixture reply
          --reply-file <path>    Read the fixture reply from a file
          --window N             Near-end level window, in chunks (default: 10)
          --aec MODE             `apple`, `localvqe` (AEC only), or
                                 `localvqe-joint` (AEC + noise suppression).
                                 Defaults to the saved setting / CANVAS_AEC.

        Run it with the built-in speakers selected as output and at normal
        volume. It speaks the fixture reply; talk over it ("no, stop") and it
        prints, per attempt, the time from your speech onset to the first
        non-empty partial and to the interruption.
        """

    static func parse(_ arguments: [String]) throws -> BargeInConfig {
        var config = BargeInConfig()
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--help", "-h":
                throw LiveError.helpRequested
            case "--aec":
                index += 1
                guard index < arguments.count,
                      let choice = EchoCancellerChoice(rawValue: arguments[index]) else {
                    throw LiveError.badValue(
                        "--aec", index < arguments.count ? arguments[index] : "",
                        "apple, localvqe, or localvqe-joint")
                }
                config.aec = choice
            case "--model":
                index += 1
                guard index < arguments.count,
                      let model = Model(rawValue: arguments[index]) else {
                    throw LiveError.badValue("--model", arguments[index], "eou or parakeet")
                }
                config.model = model
            case "--attempts":
                index += 1
                guard index < arguments.count, let count = Int(arguments[index]), count > 0 else {
                    throw LiveError.missingValue("--attempts")
                }
                config.attempts = count
            case "--window":
                index += 1
                guard index < arguments.count, let count = Int(arguments[index]), count > 0 else {
                    throw LiveError.missingValue("--window")
                }
                config.levelWindow = count
            case "--reply":
                index += 1
                guard index < arguments.count else {
                    throw LiveError.missingValue("--reply")
                }
                config.reply = arguments[index]
            case "--reply-file":
                index += 1
                guard index < arguments.count else {
                    throw LiveError.missingValue("--reply-file")
                }
                config.reply = try String(
                    contentsOf: URL(fileURLWithPath: arguments[index]), encoding: .utf8)
            default:
                throw LiveError.unknownFlag(arguments[index])
            }
            index += 1
        }
        return config
    }
}

extension VoiceCheck {

    static func runBargeIn(arguments: [String]) async throws {
        let config = try BargeInConfig.parse(arguments)

        print("Canvas barge-in check — VOI-90")
        print("  recogniser: \(config.model.rawValue)")
        print("  attempts:   \(config.attempts)")
        print("  aec:        \(config.aec.rawValue) — \(config.aec.consequence)")
        print("")

        print("loading Silero VAD…")
        let classifier = try await ConverseVAD.load()

        print("loading ASR (\(config.model.rawValue))…")
        let liveConfig = LiveConfig()
        let transcriber: any StreamingTranscribing
        switch config.model {
        case .eou:
            let asr = LiveEouASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        case .parakeet:
            let asr = LiveParakeetASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        }

        print("loading PocketTTS…")
        let player = BargeInSpeaker()
        try await player.prepare()

        let reporter = BargeInReporter()
        let levels = BargeInLevelLog()

        let interruption = InterruptionController()
        let pipeline = await Pipeline(processors: [
            VADProcessor(classifier: classifier, tuning: TurnDetectionTuning(candidateSilence: 0.9)),
            interruption,
            ASRProcessor(
                transcriber: transcriber,
                levelWindow: config.levelWindow,
                onNearEndLevel: { levels.record($0) }
            ),
            CueProcessor(),
            SpeechChunkerProcessor(),
            SpeakerSink(queue: SpeechQueue(player: player), history: nil),
            reporter,
        ])
        await pipeline.start()

        var canceller: (any EchoCancelling)?
        var reference: EchoReferenceBus?
        if config.aec != .apple {
            print("loading LocalVQE…")
            let model: LocalVQEEchoCanceller.Model = config.aec == .localvqeJoint
                ? .echoAndNoiseSuppression
                : .echoOnly
            let localvqe = try LocalVQEEchoCanceller(model: model)
            let bus = EchoReferenceBus()
            player.useEchoReference(bus)
            canceller = localvqe
            reference = bus
            print("  rendered-output reference; macOS voice processing OFF")
        }

        try await LiveMicrophone.ensurePermission()
        let microphone = LiveMicrophone(
            chunkSamples: 4_096, echoCanceller: canceller, echoReference: reference)
        print("microphone: \(microphone.inputDescription())")

        let (stream, continuation) = AsyncStream.makeStream(
            of: CapturedAudio.self, bufferingPolicy: .bufferingNewest(64))
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { continuation.finish() }
        interrupt.resume()

        try microphone.start { chunk in continuation.yield(chunk) }

        let feeding = Task {
            for await chunk in stream {
                await pipeline.push(AudioFrame(audio: chunk))
            }
        }

        print("")
        print("Select the BUILT-IN SPEAKERS and set a normal listening volume.")
        print("Each attempt plays the fixture reply. Talk over it — \"no, stop\".")
        print("")

        for attempt in 1...config.attempts {
            await reporter.beginAttempt(attempt)
            levels.beginAttempt(attempt)

            // Through the real chunker, so queue, session boundary and TTS frames are the production ones.
            await pipeline.push(LLMResponseStartFrame())
            await pipeline.push(LLMTextFrame(delta: config.reply))
            await pipeline.push(LLMResponseEndFrame(stopReason: nil))

            // Bounded so an attempt in which nobody spoke still ends.
            await reporter.waitForAttemptToSettle(timeout: 75)
            await pipeline.interrupt(reason: .stopped)
            await player.cancelCurrent()
            try? await Task.sleep(nanoseconds: 1_500_000_000)

            await reporter.printAttempt(attempt)
            levels.printAttempt(attempt)
            print("")
        }

        microphone.stop()
        continuation.finish()
        feeding.cancel()
        interrupt.cancel()
        await pipeline.stop()

        await reporter.printSummary()
        levels.printSummary()
    }
}

// MARK: - The reporter

/// `StartInterruptionFrame` reaches `interrupted(push:)`, not `process(_:push:)`, so it is timed there.
actor BargeInReporter: FrameProcessor, AudioPathReader {
    nonisolated var readsVoiceActivity: Bool { true }

    struct Attempt {
        var replyStartedAt: Double?
        var firstActivityAt: Double?
        var firstTextPartialAt: Double?
        var firstPartialText: String?
        var interruptedAt: Double?
        var replyStoppedAt: Double?
    }

    private var attempts: [Int: Attempt] = [:]
    private var current = 0

    func beginAttempt(_ index: Int) {
        current = index
        attempts[index] = Attempt()
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is TTSStartedFrame:
            if attempts[current]?.replyStartedAt == nil {
                attempts[current]?.replyStartedAt = SpeechTrace.now()
            }
        case is TTSStoppedFrame:
            attempts[current]?.replyStoppedAt = SpeechTrace.now()
        case let activity as VoiceActivityFrame:
            guard activity.isAboveThreshold,
                  attempts[current]?.replyStartedAt != nil,
                  attempts[current]?.firstActivityAt == nil else { break }
            attempts[current]?.firstActivityAt = SpeechTrace.now()
        case let interim as InterimTranscriptionFrame:
            guard !interim.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  attempts[current]?.replyStartedAt != nil,
                  attempts[current]?.firstTextPartialAt == nil else { break }
            attempts[current]?.firstTextPartialAt = SpeechTrace.now()
            attempts[current]?.firstPartialText = interim.text
        default:
            break
        }
        return .pass
    }

    func interrupted(push: Push) async {
        guard attempts[current]?.interruptedAt == nil else { return }
        attempts[current]?.interruptedAt = SpeechTrace.now()
    }

    func waitForAttemptToSettle(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let attempt = attempts[current],
               attempt.interruptedAt != nil || attempt.replyStoppedAt != nil {
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }

    func printAttempt(_ index: Int) {
        guard let attempt = attempts[index] else { return }
        guard let onset = attempt.firstActivityAt else {
            print("attempt \(index): no voice activity during the reply — nothing was measured")
            return
        }
        func delta(_ value: Double?) -> String {
            guard let value else { return "     — " }
            return String(format: "%6.0fms", value - onset)
        }
        print("attempt \(index):")
        print("  onset → first non-empty partial : \(delta(attempt.firstTextPartialAt))"
              + (attempt.firstPartialText.map { "  \"\($0)\"" } ?? "  (nothing decoded)"))
        print("  onset → StartInterruptionFrame  : \(delta(attempt.interruptedAt))"
              + (attempt.interruptedAt == nil ? "  (the reply was never interrupted)" : ""))
    }

    func printSummary() {
        let measured = attempts.values.compactMap { attempt -> Double? in
            guard let onset = attempt.firstActivityAt, let fired = attempt.interruptedAt
            else { return nil }
            return fired - onset
        }
        print("— summary —")
        print("attempts: \(attempts.count), interrupted: \(measured.count)")
        guard !measured.isEmpty else {
            print("no attempt reached StartInterruptionFrame")
            return
        }
        let worst = measured.max() ?? 0
        print(String(format: "onset → interruption: min %.0fms  max %.0fms  (VOI-90 asks for < 600 ms)",
                     measured.min() ?? 0, worst))
        print(worst < 600 ? "PASS" : "FAIL")
    }
}

final class BargeInLevelLog: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0
    private var byAttempt: [Int: [NearEndLevelSummary]] = [:]

    func beginAttempt(_ index: Int) {
        lock.lock(); current = index; byAttempt[index] = []; lock.unlock()
    }

    func record(_ summary: NearEndLevelSummary) {
        lock.lock(); byAttempt[current, default: []].append(summary); lock.unlock()
    }

    func printAttempt(_ index: Int) {
        lock.lock()
        let windows = byAttempt[index] ?? []
        lock.unlock()
        let speaking = windows.filter { $0.speakingChunks > 0 }
        guard !speaking.isEmpty else {
            print("  near-end: no windows landed while the reply was playing")
            return
        }
        let mean = speaking.map(\.meanDBFS).reduce(0, +) / Float(speaking.count)
        let peak = speaking.map(\.peakDBFS).max() ?? 0
        let text = speaking.map(\.textPartials).reduce(0, +)
        let chunks = speaking.map(\.chunks).reduce(0, +)
        print(String(
            format: "  near-end while speaking: mean %.1f dBFS  peak %.1f dBFS  partials with text %d/%d",
            mean, peak, text, chunks))
    }

    func printSummary() {
        lock.lock()
        let all = byAttempt.values.flatMap { $0 }.filter { $0.speakingChunks > 0 }
        lock.unlock()
        guard !all.isEmpty else { return }
        let mean = all.map(\.meanDBFS).reduce(0, +) / Float(all.count)
        let text = all.map(\.textPartials).reduce(0, +)
        let chunks = all.map(\.chunks).reduce(0, +)
        print(String(
            format: "near-end across all attempts: mean %.1f dBFS, %d/%d partials carried text",
            mean, text, chunks))
    }
}

// MARK: - The speaker

/// A short copy of `CanvasMac.PocketTtsUtterancePlayer`'s session path; keeps the initial frame runway against underrun.
final class BargeInSpeaker: NSObject, ReplyStreamingUtterancePlaying, @unchecked Sendable {
    private static let runway = 6

    private let manager = PocketTtsManager()
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!
    private let lock = NSLock()
    private let echoReferenceLock = NSLock()

    private var session: PocketTtsSession?
    private var frameTask: Task<Void, Never>?
    private var pending: [AVAudioPCMBuffer] = []
    private var didStart = false
    private var scheduled = 0
    private var inputFinished = false
    private var streamFinished = false
    private var onStart: (@Sendable () -> Void)?
    private var onFinished: (@Sendable () -> Void)?
    private var echoReference: EchoReferenceBus?
    private var echoReferenceTapInstalled = false

    func useEchoReference(_ reference: EchoReferenceBus?) {
        echoReferenceLock.lock(); echoReference = reference; echoReferenceLock.unlock()
    }

    func prepare() async throws {
        try await manager.initialize()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        installRenderedEchoReferenceTap()
        engine.prepare()
        try engine.start()
    }

    private func installRenderedEchoReferenceTap() {
        guard !echoReferenceTapInstalled else { return }
        node.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, _ in
            self?.publishRenderedEchoReference(buffer)
        }
        echoReferenceTapInstalled = true
    }

    private func publishRenderedEchoReference(_ buffer: AVAudioPCMBuffer) {
        echoReferenceLock.lock()
        let reference = echoReference
        echoReferenceLock.unlock()
        guard let reference, let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
        reference.publishFarEnd(
            Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))), gain: node.volume)
    }

    // MARK: ReplyStreamingUtterancePlaying

    func beginReply(onStart: @escaping @Sendable () -> Void) async -> Bool {
        await beginReply(kind: .reply, onStart: onStart)
    }

    func beginReply(kind: PlaybackKind, onStart: @escaping @Sendable () -> Void) async -> Bool {
        let opened: PocketTtsSession
        do {
            opened = try await manager.makeSession()
        } catch {
            print("  FAIL — PocketTTS session did not open: \(error)")
            return false
        }
        // Synchronous: `NSLock.lock()` is unavailable from an async context.
        func openLocked() {
            lock.lock(); defer { lock.unlock() }
            session = opened
            pending.removeAll(keepingCapacity: true)
            didStart = false
            scheduled = 0
            inputFinished = false
            streamFinished = false
            self.onStart = onStart
            node.volume = 1
        }
        openLocked()

        frameTask = Task { [weak self] in
            do {
                for try await frame in opened.frames {
                    guard let self, !Task.isCancelled else { return }
                    self.accept(frame.samples, from: opened)
                }
            } catch {
            }
            self?.streamEnded(opened)
        }
        return true
    }

    func enqueueReply(_ chunk: SpeechChunk) async {
        // Synchronous: `NSLock.lock()` is unavailable from an async context.
        func openSession() -> PocketTtsSession? {
            lock.lock(); defer { lock.unlock() }; return session
        }
        openSession()?.enqueue(chunk.text)
    }

    func finishReply(onPlaybackFinished: @escaping @Sendable () -> Void) async {
        func mark() -> PocketTtsSession? {
            lock.lock(); defer { lock.unlock() }
            onFinished = onPlaybackFinished
            inputFinished = true
            return session
        }
        mark()?.finish()
    }

    // MARK: UtterancePlaying

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        // The app uses only the reply-streaming path, so a per-utterance call is reported, not synthesised.
        print("  (unexpected per-utterance play: \"\(chunk.text)\")")
        onStart()
    }

    func cancelCurrent() async {
        func take() -> PocketTtsSession? {
            lock.lock(); defer { lock.unlock() }
            let open = session
            session = nil
            pending.removeAll(keepingCapacity: true)
            didStart = false
            scheduled = 0
            onFinished = nil
            return open
        }
        let open = take()
        frameTask?.cancel()
        node.stop()
        node.volume = 1
        echoReferenceSnapshot()?.replyInterrupted()
        if let open { Task.detached { await open.cancel() } }
    }

    // MARK: Frame plumbing

    private func accept(_ samples: [Float], from source: PocketTtsSession) {
        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { source in
            channel[0].update(from: source.baseAddress!, count: samples.count)
        }

        lock.lock()
        guard session === source else { lock.unlock(); return }
        var started: (@Sendable () -> Void)?
        if didStart {
            scheduleLocked(buffer, from: source)
        } else {
            pending.append(buffer)
            if pending.count >= Self.runway {
                for queued in pending { scheduleLocked(queued, from: source) }
                pending.removeAll(keepingCapacity: true)
                didStart = true
                started = onStart
                onStart = nil
                node.play()
            }
        }
        lock.unlock()
        started?()
    }

    /// Must be called with `lock` held.
    private func scheduleLocked(_ buffer: AVAudioPCMBuffer, from source: PocketTtsSession) {
        scheduled += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            self?.played(source)
        }
    }

    private func played(_ source: PocketTtsSession) {
        lock.lock()
        guard session === source else { lock.unlock(); return }
        scheduled = max(0, scheduled - 1)
        let finished = scheduled == 0 && streamFinished && inputFinished
        let callback = finished ? onFinished : nil
        if finished { onFinished = nil }
        lock.unlock()
        if finished { echoReferenceSnapshot()?.replyEnded() }
        callback?()
    }

    private func streamEnded(_ source: PocketTtsSession) {
        lock.lock()
        guard session === source else { lock.unlock(); return }
        streamFinished = true
        if !didStart, !pending.isEmpty {
            for queued in pending { scheduleLocked(queued, from: source) }
            pending.removeAll(keepingCapacity: true)
            didStart = true
            let started = onStart
            onStart = nil
            node.play()
            lock.unlock()
            started?()
            return
        }
        let finished = scheduled == 0 && inputFinished
        let callback = finished ? onFinished : nil
        if finished { onFinished = nil }
        lock.unlock()
        if finished { echoReferenceSnapshot()?.replyEnded() }
        callback?()
    }

    private func echoReferenceSnapshot() -> EchoReferenceBus? {
        echoReferenceLock.lock()
        defer { echoReferenceLock.unlock() }
        return echoReference
    }
}
