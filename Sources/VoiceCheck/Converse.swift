import AVFoundation
import Base
import Runtime
import KnowledgeBase
import Perceive
import Decide
import Compose
import Stage
import Work
import CanvasAssembly
import FluidAudio
import Foundation
import SmartTurnKit

// The app's processor chain built from the same `CanvasCore` types, since `CanvasMac` cannot be imported; audio is pushed with `Pipeline.push`.
extension VoiceCheck {

    static func runConverse(arguments: [String]) async throws {
        let config = try ConverseConfig.parse(arguments)

        if case let .file(url) = config.source, !FileManager.default.fileExists(atPath: url.path) {
            throw LiveError.fileNotFound(url)
        }

        print(config.banner())
        print("")

        let setup: LiveLLMSetup
        do {
            setup = try LiveLLMSetup.resolve(sessionID: config.sessionID)
        } catch {
            print("FAIL — converse needs a credential the same way the app does: add")
            print("CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY to the repository's .env, then try again.")
            exit(1)
        }
        print("credential: \(setup.credential)")

        print("loading Silero VAD…")
        let classifier: any VoiceActivityClassifying
        let turnTuning: TurnDetectionTuning
        if let modelPath = config.smartTurnModel {
            // `VADProcessor` takes no confirmer, so Smart Turn is spliced into the VAD classifier, as in `LiveVoiceActivity`.
            let runtime = try SmartTurnRuntimeFactory.make(modelPath: modelPath)
            if let onnxRuntime = runtime as? SmartTurnONNXRuntime {
                let warmStart = Date()
                await onnxRuntime.warmUp()
                print(String(
                    format: "Smart Turn v3 loaded in %.0f ms, warm-up inference %.0f ms"
                        + " (excluded from every timing below) — ONNX Runtime, CPU EP,"
                        + " CoreML EP deliberately off",
                    onnxRuntime.loadMilliseconds, Date().timeIntervalSince(warmStart) * 1000))
            }
            classifier = try await ConverseSmartTurnVoiceActivity.load(
                smartTurn: runtime,
                candidateSeconds: ConverseConfig.smartTurnCandidateSeconds,
                maximumSeconds: ConverseConfig.smartTurnMaximumSeconds,
                threshold: ConverseConfig.smartTurnThreshold,
                baselineMilliseconds: ConverseConfig.smartTurnBaselineMilliseconds)
            turnTuning = TurnDetectionTuning(
                candidateSilence: ConverseConfig.smartTurnCandidateSeconds,
                maximumSilence: ConverseConfig.smartTurnMaximumSeconds)
        } else {
            classifier = try await ConverseVAD.load()
            turnTuning = TurnDetectionTuning(candidateSilence: 0.9)
        }

        print("loading ASR (\(config.model.rawValue))…")
        let transcriber: any StreamingTranscribing
        let liveConfig = LiveConfig()
        switch config.model {
        case .eou:
            let asr = LiveEouASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        case .parakeet:
            let asr = LiveParakeetASR(config: liveConfig)
            try await asr.load()
            transcriber = asr
        case .both:
            // Unreachable: `ConverseConfig.parse` refuses `--model both`.
            preconditionFailure("converse does not support --model both")
        }

        let history = ConversationHistoryStore()
        let contextCache = ConverseContextCache(setup.context)
        let voiceContext = VoiceContext(store: FactStore())

        let interruption = InterruptionController()
        let trace = TraceProcessor()
        let reporter = ConverseReporter(trace: trace)

        let replies = SpokenReplyHistory(store: history)
        let pipeline = await Pipeline(processors: [
            VADProcessor(classifier: classifier, tuning: turnTuning),
            interruption,
            ASRProcessor(transcriber: transcriber),
            UserContextAggregator(store: history),
            VoiceTurnNode(
                sender: LiveSender(),
                credential: setup.credential,
                context: { contextCache.snapshot(refreshing: voiceContext, sessionID: config.sessionID) }
            ),
            CueProcessor(),
            AssistantContextAggregator(replies: replies),
            ConfirmationGate(
                classifier: ConverseConfirmationClassifier(sender: LiveSender(), credential: setup.credential)
            ),
            DispatchSink(dispatcher: ConverseDispatcher()),
            SpeechChunkerProcessor(),
            SpeakerSink(queue: SpeechQueue(player: ConverseUtterancePlayer()), history: replies),
            trace,
            OutcomeGate(),
            reporter,
        ])
        await pipeline.start()

        switch config.source {
        case let .file(url):
            try await feedFile(url, pipeline: pipeline)
        case .microphone:
            try await feedMicrophone(pipeline: pipeline)
        }

        // Wait for every turn to resolve: `pipeline.stop()` would cancel an LLM call still streaming.
        await waitForQuiescence(reporter: reporter, maxWait: 60)

        await pipeline.stop()
        await reporter.summary()
    }

    private static func waitForQuiescence(reporter: ConverseReporter, maxWait: TimeInterval) async {
        let deadline = Date().addingTimeInterval(maxWait)
        while Date() < deadline {
            let opened = await reporter.openedTurns
            let resolved = await reporter.resolvedTurns
            if opened > 0, opened == resolved {
                // Let the reply's audio finish before `pipeline.stop()` tears the speaker down.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    // MARK: - Sources

    /// Paced by the wall clock like a microphone, as `LiveCheck.feedFile`.
    private static func feedFile(_ url: URL, pipeline: Pipeline) async throws {
        let samples = try WavReader.samples(of: url)
        let chunkSamples = 4_096 // 256ms @ 16kHz, the VAD's fixed window.
        let chunkDuration: TimeInterval = 0.256
        let tailChunks = Int(2.0 / chunkDuration) // 2s so the last turn's silence threshold can fire.
        let audioChunks = (samples.count + chunkSamples - 1) / chunkSamples

        print(String(
            format: "feeding %.2fs of audio as %d chunks + %d chunks of tail silence",
            Double(samples.count) / 16_000, audioChunks, tailChunks))

        let started = Date()
        var index = 0
        while index < audioChunks + tailChunks {
            let deadline = started.addingTimeInterval(Double(index) * chunkDuration)
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }

            let chunk: [Float]
            if index < audioChunks {
                let start = index * chunkSamples
                let end = min(start + chunkSamples, samples.count)
                var slice = Array(samples[start..<end])
                // Pad with silence: `VadManager` pads a short chunk with its last sample, a DC step the VAD reads as energy.
                if slice.count < chunkSamples {
                    slice.append(contentsOf: [Float](repeating: 0, count: chunkSamples - slice.count))
                }
                chunk = slice
            } else {
                chunk = [Float](repeating: 0, count: chunkSamples)
            }

            await pipeline.push(AudioFrame(audio: CapturedAudio(samples: chunk, sampleRate: 16_000)))
            index += 1
        }

        print("audio exhausted — settling for 3s so the reply can finish")
        try? await Task.sleep(nanoseconds: 3_000_000_000)
    }

    private static func feedMicrophone(pipeline: Pipeline) async throws {
        try await LiveMicrophone.ensurePermission()
        let microphone = LiveMicrophone(chunkSamples: 4_096)
        print("microphone: \(microphone.inputDescription())")

        let (stream, continuation) = AsyncStream.makeStream(
            of: CapturedAudio.self, bufferingPolicy: .bufferingNewest(64))

        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        interrupt.setEventHandler { continuation.finish() }
        interrupt.resume()

        try microphone.start { chunk in continuation.yield(chunk) }
        print("listening — speak, then wait for a reply. ctrl-C ends the run and prints the summary.")

        var reportedFirstBuffer = false
        for await chunk in stream {
            if !reportedFirstBuffer, let report = microphone.firstBuffer() {
                reportedFirstBuffer = true
                print("first tap buffer: \(report)")
            }
            await pipeline.push(AudioFrame(audio: chunk))
        }

        microphone.stop()
        interrupt.cancel()
        print("microphone stopped — settling for 2s")
        try? await Task.sleep(nanoseconds: 2_000_000_000)
    }
}

// MARK: - Configuration

struct ConverseConfig: Sendable {
    var source: LiveSource = .microphone
    var sessionID: String = "voicecheck-converse"
    var model: LiveModelChoice = .eou

    // MARK: Smart Turn
    // Smart Turn: `nil` (the default) keeps the flat ~900 ms threshold; values match `live` so the tools stay comparable.

    var smartTurnModel: URL?

    static let smartTurnCandidateSeconds: TimeInterval = 0.2
    static let smartTurnMaximumSeconds: TimeInterval = 2.5
    static let smartTurnThreshold: Float = 0.5
    static let smartTurnBaselineMilliseconds: Int = 900

    static func parse(_ args: [String]) throws -> ConverseConfig {
        var config = ConverseConfig()
        var index = 0
        func next(_ flag: String) throws -> String {
            index += 1
            guard index < args.count else { throw LiveError.missingValue(flag) }
            return args[index]
        }

        while index < args.count {
            let flag = args[index]
            switch flag {
            case "--mic":
                config.source = .microphone
            case "--file":
                config.source = .file(URL(fileURLWithPath: try next(flag)))
            case "--session":
                config.sessionID = try next(flag)
            case "--model":
                let raw = try next(flag)
                guard let choice = LiveModelChoice(rawValue: raw), choice != .both else {
                    throw LiveError.badValue(flag, raw, "eou | parakeet")
                }
                config.model = choice
            case "--smart-turn":
                config.smartTurnModel = URL(fileURLWithPath: try next(flag))
            case "--help", "-h":
                throw LiveError.helpRequested
            default:
                throw LiveError.unknownFlag(flag)
            }
            index += 1
        }
        return config
    }

    func banner() -> String {
        var lines = ["VoiceCheck converse — the real Pipeline, the real processors, a real reply, spoken out loud"]
        switch source {
        case .microphone:
            lines.append("  input      microphone, continuous, AEC on (ctrl-C to stop)")
        case let .file(url):
            lines.append("  input      \(url.path) — fed in 256 ms chunks at wall-clock speed")
        }
        lines.append("  session    \(sessionID)")
        lines.append("  ASR model  \(model.rawValue)")
        lines.append("  speech out AVSpeechSynthesizer (SystemUtterancePlayer's shape, duplicated for the module reason above)")
        lines.append("  smart turn " + (smartTurnModel.map {
            "\($0.path)  \(Int(ConverseConfig.smartTurnCandidateSeconds * 1000))ms candidate →"
                + " Smart Turn decides → \(Int(ConverseConfig.smartTurnMaximumSeconds * 1000))ms ceiling,"
                + " threshold \(String(format: "%.2f", ConverseConfig.smartTurnThreshold)),"
                + " ONNX Runtime CPU EP (CoreML EP deliberately NOT registered)."
                + " BASELINE \(ConverseConfig.smartTurnBaselineMilliseconds)ms flat — not used to end a"
                + " turn in this run, printed beside every decision so the two can be compared"
        } ?? "not enabled (--smart-turn <model.onnx>) — flat ~900ms threshold only"))
        return lines.joined(separator: "\n")
    }

    static let usage = """
    swift run VoiceCheck converse [options]

      --mic                     continuous microphone capture with AEC (default)
      --file <path.wav>         a 16 kHz mono WAV, fed in 256ms chunks at wall-clock speed
      --session <id>            session id for VoiceContext/FactStore (default: voicecheck-converse)
      --model eou|parakeet      which streaming ASR to run (default: eou — 179ms first partial
                                against Parakeet's measured 3648ms, per Q5's spike)

      --smart-turn <path.onnx>  semantic endpointing, same semantics as `live --smart-turn`:
                                at 200ms of silence, ask Smart Turn v3 whether the sentence is
                                finished, and end the turn now or keep listening, up to a 2.5s
                                ceiling. OFF by default. Each decision prints what the flat
                                ~900ms threshold would have done.
                                Model: huggingface.co/pipecat-ai/smart-turn-v3
                                → smart-turn-v3.2-cpu.onnx (8.3 MB, BSD-2-Clause)
    """
}

// MARK: - VAD

/// Same as `LiveVoiceActivity` without dashboard reporting.
actor ConverseVAD: VoiceActivityClassifying {
    private let manager: VadManager
    private let threshold: Float
    private var state: VadStreamState = .initial()

    static func load() async throws -> ConverseVAD {
        let manager = try await VadManager()
        let threshold = await manager.currentConfig.defaultThreshold
        return ConverseVAD(manager: manager, threshold: threshold)
    }

    private init(manager: VadManager, threshold: Float) {
        self.manager = manager
        self.threshold = threshold
    }

    func classify(_ audio: CapturedAudio) async throws -> Bool {
        let result = try await manager.processStreamingChunk(audio.samples, state: state, config: .default)
        state = result.state
        return result.probability >= threshold
    }
}

/// Reports speech while Smart Turn says "not finished", holding `VADProcessor`'s turn open up to the ceiling; see `LiveVoiceActivity`.
actor ConverseSmartTurnVoiceActivity: VoiceActivityClassifying {
    private let manager: VadManager
    private let threshold: Float
    private let smartTurn: SmartTurnDetectorRuntime
    private let candidateSeconds: TimeInterval
    private let maximumSeconds: TimeInterval
    private let scoreThreshold: Float
    private let baselineMilliseconds: Int
    private let startedAt = Date()
    private var state: VadStreamState = .initial()
    /// 8 s at 16 kHz, the model's input contract.
    private var window: [Float] = []

    // Real silence, kept apart from what is reported downstream while a turn is held.
    private var turnOpen = false
    private var realSilence: TimeInterval = 0
    private var lastTick: Date?
    private var decisionsThisRun = 0

    static func load(
        smartTurn: SmartTurnDetectorRuntime, candidateSeconds: TimeInterval,
        maximumSeconds: TimeInterval, threshold: Float, baselineMilliseconds: Int
    ) async throws -> ConverseSmartTurnVoiceActivity {
        let manager = try await VadManager()
        let vadThreshold = await manager.currentConfig.defaultThreshold
        return ConverseSmartTurnVoiceActivity(
            manager: manager, threshold: vadThreshold, smartTurn: smartTurn,
            candidateSeconds: candidateSeconds, maximumSeconds: maximumSeconds,
            scoreThreshold: threshold, baselineMilliseconds: baselineMilliseconds)
    }

    private init(
        manager: VadManager, threshold: Float, smartTurn: SmartTurnDetectorRuntime,
        candidateSeconds: TimeInterval, maximumSeconds: TimeInterval,
        scoreThreshold: Float, baselineMilliseconds: Int
    ) {
        self.manager = manager
        self.threshold = threshold
        self.smartTurn = smartTurn
        self.candidateSeconds = candidateSeconds
        self.maximumSeconds = maximumSeconds
        self.scoreThreshold = scoreThreshold
        self.baselineMilliseconds = baselineMilliseconds
    }

    func classify(_ audio: CapturedAudio) async throws -> Bool {
        let result = try await manager.processStreamingChunk(audio.samples, state: state, config: .default)
        state = result.state
        let above = result.probability >= threshold

        window.append(contentsOf: audio.samples)
        if window.count > 8 * 16_000 { window.removeFirst(window.count - 8 * 16_000) }

        let now = Date()
        let elapsed = lastTick.map { now.timeIntervalSince($0) } ?? 0
        lastTick = now

        if above {
            if decisionsThisRun > 0 {
                reportResumed(heldSilence: realSilence)
            }
            turnOpen = true
            realSilence = 0
            decisionsThisRun = 0
            return true
        }
        guard turnOpen else { return false }
        realSilence += elapsed

        // The ceiling overrides the model, so a misprediction cannot hang the conversation.
        if realSilence >= maximumSeconds {
            report(silence: realSilence, score: nil, timing: nil, verdict: .ceiling)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }

        guard realSilence >= candidateSeconds else { return false }

        // A throw and an abstention both mean no opinion; fall through to the silence rule.
        guard let score = try? await smartTurn.completeness(window) else {
            report(silence: realSilence, score: nil, timing: nil, verdict: .abstained)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }
        let timing = await smartTurn.lastTiming
        decisionsThisRun += 1

        if score >= scoreThreshold {
            report(silence: realSilence, score: score, timing: timing, verdict: .endTurn)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }

        report(
            silence: realSilence, score: score, timing: timing,
            verdict: .keepListening(consecutive: decisionsThisRun))
        // Report speech to hold the turn open.
        return true
    }

    /// Same wording as `LiveDashboard.smartTurnDecision`.
    private func report(
        silence: TimeInterval, score: Float?, timing: SmartTurnTiming?, verdict: SmartTurnVerdict
    ) {
        let milliseconds = Int((silence * 1000).rounded())
        let scoreText = score.map { String(format: "smartturn %.2f", $0) } ?? "smartturn —"

        let comparison: String
        switch verdict {
        case .endTurn:
            comparison = milliseconds >= baselineMilliseconds
                ? "vs \(baselineMilliseconds)ms fixed: would also have ended, \(milliseconds - baselineMilliseconds)ms ago"
                : "vs \(baselineMilliseconds)ms fixed: would wait \(baselineMilliseconds - milliseconds)ms more"
        case .keepListening:
            comparison = milliseconds >= baselineMilliseconds
                ? "vs \(baselineMilliseconds)ms fixed: WOULD HAVE CUT THE SPEAKER OFF"
                    + " \(milliseconds - baselineMilliseconds)ms ago"
                : "vs \(baselineMilliseconds)ms fixed: would cut in \(baselineMilliseconds - milliseconds)ms"
        case .ceiling:
            comparison = "vs \(baselineMilliseconds)ms fixed: would have ended \(milliseconds - baselineMilliseconds)ms ago"
        case .abstained:
            comparison = "vs \(baselineMilliseconds)ms fixed: would wait \(max(0, baselineMilliseconds - milliseconds))ms more"
        }

        let decision: String
        switch verdict {
        case .endTurn:
            decision = "complete → END TURN"
        case let .keepListening(consecutive):
            decision = "incomplete → keep listening" + (consecutive > 1 ? " (held \(consecutive)×)" : "")
        case .ceiling:
            decision = "ceiling \(Int(maximumSeconds * 1000))ms → END TURN"
        case .abstained:
            decision = "abstained → falls through to the silence rule"
        }

        var line = "silence \(milliseconds)ms · \(scoreText) \(decision)      (\(comparison))"
        if let timing {
            line += String(
                format: "  [mel %.1fms + onnx %.1fms]", timing.melMilliseconds, timing.inferenceMilliseconds)
        }
        emit("SMART-TURN", line)
    }

    /// Same wording as `LiveDashboard.smartTurnResumed`.
    private func reportResumed(heldSilence: TimeInterval) {
        let milliseconds = Int((heldSilence * 1000).rounded())
        var line = "speaker RESUMED after \(milliseconds)ms of silence — one turn, not two"
        if milliseconds >= baselineMilliseconds {
            line += "      (vs \(baselineMilliseconds)ms fixed: the sentence WOULD HAVE BEEN CUT IN HALF"
                + " \(milliseconds - baselineMilliseconds)ms ago)"
        } else {
            line += "      (vs \(baselineMilliseconds)ms fixed: survived, with"
                + " \(baselineMilliseconds - milliseconds)ms to spare)"
        }
        emit("SMART-TURN", line)
    }

    private func emit(_ tag: String, _ message: String) {
        let stamp = String(format: "[%7.3fs]", Date().timeIntervalSince(startedAt))
        print("\(stamp) \(tag.padding(toLength: 11, withPad: " ", startingAt: 0)) \(message)")
        fflush(stdout)
    }
}

// MARK: - Context cache

/// Copy of `VoicePipelineFactory`'s cache for `LLMProcessor.context`, which is a non-throwing closure.
private final class ConverseContextCache: @unchecked Sendable {
    private let lock = NSLock()
    private var current: VoiceContext.Assembled

    init(_ initial: VoiceContext.Assembled) { current = initial }

    func snapshot(refreshing voiceContext: VoiceContext, sessionID: String) -> VoiceContext.Assembled {
        if let fresh = try? voiceContext.assemble(sessionID: sessionID) {
            lock.lock(); current = fresh; lock.unlock()
        }
        lock.lock(); defer { lock.unlock() }
        return current
    }
}

// MARK: - Dispatch

/// Records a dispatch instead of writing it, so the diagnostic cannot inject work into a live session.
struct ConverseDispatcher: VoiceDispatching {
    func dispatch(_ confirmed: ConfirmedBrief) async throws {
        print("  [would dispatch] \(confirmed.brief)")
    }
}

// MARK: - Speech synthesis

/// Copy of `CanvasMac.SystemUtterancePlayer`: same rate and `didStart` signal, so `.firstAudio` marks real sound.
final class ConverseUtterancePlayer: NSObject, UtterancePlaying, @unchecked Sendable {
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?
    private var onStart: (@Sendable () -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func play(_ chunk: SpeechChunk, onStart: @escaping @Sendable () -> Void) async {
        let utterance = AVSpeechUtterance(string: chunk.text)
        utterance.rate = 0.55
        self.onStart = onStart
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            self.continuation = continuation
            synthesizer.speak(utterance)
        }
    }

    func cancelCurrent() async {
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        resume()
    }

    private func resume() {
        continuation?.resume()
        continuation = nil
    }
}

extension ConverseUtterancePlayer: AVSpeechSynthesizerDelegate {
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        let handler = onStart
        onStart = nil
        handler?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        resume()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        resume()
    }
}

// MARK: - Confirmation classification

/// Copy of `CanvasMac.LiveConfirmationClassifier`, which cannot be imported.
struct ConverseConfirmationClassifier: ConfirmationClassifying {
    enum ClassifyError: LocalizedError {
        case provider(message: String)
        case malformedResponse(String)
        case malformedRequest(String)

        var errorDescription: String? {
            switch self {
            case let .provider(message): return message
            case let .malformedResponse(detail): return "Malformed classifier response: \(detail)"
            case let .malformedRequest(detail): return "Could not build classifier request: \(detail)"
            }
        }
    }

    private let sender: any VoiceStreaming
    private let credential: VoiceCredential
    private let model: String

    init(sender: any VoiceStreaming, credential: VoiceCredential, model: String = VoiceRequest.defaultModel) {
        self.sender = sender
        self.credential = credential
        self.model = model
    }

    func classify(brief: String, reply: String) async throws -> ConfirmationDecision {
        let request = try Self.buildRequest(credential: credential, model: model, brief: brief, reply: reply)

        var text = ""
        for try await delta in VoiceStream.events(from: sender.stream(HTTPRequest(request)), wireFormat: credential.wireFormat) {
            switch delta {
            case let .text(chunk):
                text += chunk
            case let .providerError(message):
                throw ClassifyError.provider(message: message)
            case .toolCall, .toolCallStarted, .finished, .textBlockEnded, .unknown, .usage:
                continue
            }
        }

        return try Self.decision(from: text)
    }

    private static let instructions = """
        You are classifying a reply to a pending confirmation in a hands-free \
        voice assistant. The assistant proposed a BRIEF describing work it \
        wants to do; the person replied. Decide what their reply means for \
        that brief.

        Do not pattern-match on individual words. A reply that opens with an \
        affirmation but goes on to narrow, qualify, or change the brief is an \
        AMEND, not a CONFIRM — someone being asked to confirm is exactly the \
        person who has just thought of a refinement, so amend is the likely \
        case, not the exception. Example: "yes — but only the empty-file \
        case, not the whole suite" is an amend whose revised brief keeps only \
        the empty-file case.

        Respond with ONLY one JSON object, no other text, in exactly one of \
        these shapes:
        {"decision": "confirm"}
        {"decision": "amend", "revised_brief": "<the brief, rewritten to match what they actually want>"}
        {"decision": "cancel"}
        """

    private static func userMessage(brief: String, reply: String) -> String {
        "Proposed brief: \(brief)\n\nReply: \(reply)"
    }

    private static func buildRequest(
        credential: VoiceCredential, model: String, brief: String, reply: String
    ) throws -> URLRequest {
        let message = userMessage(brief: brief, reply: reply)
        switch credential.wireFormat {
        case .anthropicMessages: return try anthropicRequest(credential, model, message)
        case .openAIResponses: return try openAIRequest(credential, model, message)
        case .chatGPTResponses: return try openAIRequest(credential, model, message)
        case .openAIChatCompletions:
            // A custom endpoint goes through the authoring path, which this tool does not drive.
            throw ClassifyError.malformedRequest("VoiceCheck does not classify a custom endpoint")
        }
    }

    private static func anthropicRequest(
        _ credential: VoiceCredential, _ model: String, _ message: String
    ) throws -> URLRequest {
        let endpoint = "https://api.anthropic.com/v1/messages"
        guard let url = URL(string: endpoint) else {
            throw ClassifyError.malformedRequest("bad endpoint \(endpoint)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")

        switch credential.kind {
        case .claudeOAuth:
            request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        case .anthropicAPIKey:
            request.setValue(credential.token, forHTTPHeaderField: "x-api-key")
        case .openAIAPIKey:
            break // unreachable: wireFormat routed us here
        case .chatGPTSubscription:
            break // unreachable: wireFormat routed us here
        case .customAPIKey:
            break // unreachable: wireFormat routed us here
        case .bicycleFastMode, .cursorCLI:
            break // unreachable: wireFormat routed us here
        }

        let body: [String: Any] = [
            "model": model,
            "max_tokens": 300,
            "system": instructions,
            "messages": [["role": "user", "content": message]],
            "stream": true,
        ]
        request.httpBody = try encode(body)
        return request
    }

    private static func openAIRequest(
        _ credential: VoiceCredential, _ model: String, _ message: String
    ) throws -> URLRequest {
        let endpoint = "https://api.openai.com/v1/responses"
        guard let url = URL(string: endpoint) else {
            throw ClassifyError.malformedRequest("bad endpoint \(endpoint)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue("Bearer \(credential.token)", forHTTPHeaderField: "Authorization")

        let body: [String: Any] = [
            "model": model,
            "instructions": instructions,
            "input": message,
            "stream": true,
        ]
        request.httpBody = try encode(body)
        return request
    }

    private static func encode(_ body: [String: Any]) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        } catch {
            throw ClassifyError.malformedRequest(error.localizedDescription)
        }
    }

    private static func decision(from text: String) throws -> ConfirmationDecision {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}"), start <= end else {
            throw ClassifyError.malformedResponse("no JSON object in response: \(text)")
        }
        let jsonSlice = text[start...end]
        guard let data = jsonSlice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decision = object["decision"] as? String
        else {
            throw ClassifyError.malformedResponse("unparseable JSON: \(jsonSlice)")
        }

        switch decision {
        case "confirm":
            return .confirm
        case "amend":
            guard let revisedBrief = (object["revised_brief"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !revisedBrief.isEmpty
            else {
                throw ClassifyError.malformedResponse("amend with no usable revised_brief: \(jsonSlice)")
            }
            return .amend(brief: revisedBrief)
        case "cancel":
            return .cancel
        default:
            throw ClassifyError.malformedResponse("unrecognised decision \(decision)")
        }
    }
}

// MARK: - Reporting

/// Sits behind `OutcomeGate`, so it sees one de-duplicated `OutcomeFrame` per turn.
actor ConverseReporter: FrameProcessor {
    private let trace: TraceProcessor
    private var turnIndex = 0
    private var transcript = ""
    /// Ignores a late `TranscriptionFrame` that would overwrite the next turn's transcript.
    private var reported = false
    private var turnsReported = 0
    private var dispatchesConfirmed = 0

    init(trace: TraceProcessor) {
        self.trace = trace
    }

    /// Opened (`UserStoppedSpeakingFrame`) vs resolved turns; see `waitForQuiescence`.
    var openedTurns: Int { turnIndex }
    var resolvedTurns: Int { turnsReported }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        switch frame {
        case is UserStartedSpeakingFrame:
            // Reset at the utterance start: interim frames arrive before `UserStoppedSpeakingFrame`, so resetting there wipes them.
            transcript = ""
            reported = false

        case is UserStoppedSpeakingFrame:
            turnIndex += 1

        case let interim as InterimTranscriptionFrame:
            // The confirmed `TranscriptionFrame` queues behind the whole LLM call, so the last interim is what was heard.
            if !interim.text.isEmpty { transcript = interim.text }

        case let transcription as TranscriptionFrame:
            guard !reported else { break } // see `reported`
            transcript = transcription.text

        case let confirmation as ConfirmationRequestFrame:
            await report(outcomeLine: "confirmation requested — awaiting reply: \"\(confirmation.brief)\"",
                         dispatchConfirmed: false)

        case let outcome as OutcomeFrame:
            let isAnswered: Bool
            if case .answered = outcome.outcome { isAnswered = true } else { isAnswered = false }
            let confirmed: Bool
            if case .dispatched = outcome.outcome { confirmed = true } else { confirmed = false }
            await report(
                outcomeLine: isAnswered ? nil : Self.describe(outcome.outcome),
                dispatchConfirmed: confirmed)

        default:
            break
        }
        if ProcessInfo.processInfo.environment["VOICECHECK_CONVERSE_TRACE"] == "1" {
            var detail = ""
            if let interim = frame as? InterimTranscriptionFrame { detail = " text=\"\(interim.text)\"" }
            if let final = frame as? TranscriptionFrame { detail = " text=\"\(final.text)\"" }
            FileHandle.standardError.write(Data("  [reporter saw] \(type(of: frame))\(detail)\n".utf8))
        }
        return .pass
    }

    private func report(outcomeLine: String?, dispatchConfirmed: Bool) async {
        turnsReported += 1
        reported = true
        if dispatchConfirmed { dispatchesConfirmed += 1 }
        let summary = await trace.currentSummary ?? "no end-of-utterance recorded"
        print(String(format: "turn %d  %@   \"%@\"", turnIndex, summary, transcript))
        print("  dispatch confirmed: \(dispatchConfirmed ? "yes" : "no")")
        if let outcomeLine {
            print("  outcome: \(outcomeLine)")
        }
    }

    func summary() {
        print("")
        print("\(turnsReported) turn(s) reported, \(dispatchesConfirmed) dispatch(es) confirmed.")
    }

    private static func describe(_ outcome: TurnOutcome) -> String {
        switch outcome {
        case .idle: return "idle — heard nothing worth acting on"
        case let .answered(reply): return "answered: \"\(reply.text)\""
        case let .dispatched(brief, _, _): return "dispatched: \"\(brief)\""
        case let .continuingExistingResearch(brief): return "continuing existing research: \"\(brief)\""
        case let .lookingUp(brief): return "looking up: \"\(brief)\""
        case let .failed(reason): return "failed: \(reason)"
        case .abandoned(.bargeIn): return "abandoned — interrupted mid-flight"
        case .abandoned(.cancelled): return "abandoned — cancelled"
        case .abandoned(.judgedNotARequest): return "abandoned — judged not to be a request"
        case let .abandoned(.internal(reason)): return "abandoned — \(reason)"
        }
    }
}
