import AVFoundation
import Base
import Runtime
import KnowledgeBase
import Perceive
import Compose
import Stage
import CanvasAssembly
import FluidAudio
import Foundation
import SmartTurnKit

// Shipping processors; the ASR and sender adapters are copies because `CanvasMac` is an executable target and cannot be imported.

/// Forwards every frame (`.pass` on every branch), so it never blocks anything downstream.
actor LiveTap: FrameProcessor {
    private let lane: LiveLaneModel
    private let dashboard: LiveDashboard

    init(lane: LiveLaneModel, dashboard: LiveDashboard) {
        self.lane = lane
        self.dashboard = dashboard
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        await dashboard.observe(frame, lane: lane)
        return .pass
    }

    func interrupted(push: Push) async {
        await dashboard.interrupted(lane: lane)
    }
}

/// Mirrors `CanvasMac.LiveSileroVAD.classify(_:)`. With Smart Turn on, reports speech while the
/// model says "not finished". Pass it as `VADProcessor`'s `confirmer`.
actor LiveVoiceActivity: VoiceActivityClassifying {
    private let manager: VadManager
    private let threshold: Float
    private let lane: LiveLaneModel
    private let config: LiveConfig
    private let dashboard: LiveDashboard
    private let smartTurn: SmartTurnDetectorRuntime?
    private var state: VadStreamState = .initial()
    /// 8 s at 16 kHz, the model's input contract.
    private var window: [Float] = []

    // Real silence, kept apart from what is reported downstream while a turn is held.
    private var turnOpen = false
    private var realSilence: TimeInterval = 0
    private var lastTick: Date?
    private var decisionsThisRun = 0

    static func load(
        lane: LiveLaneModel, config: LiveConfig, dashboard: LiveDashboard,
        smartTurn: SmartTurnDetectorRuntime?
    ) async throws -> LiveVoiceActivity {
        let manager = try await VadManager(config: VadConfig(defaultThreshold: config.vadThreshold))
        return LiveVoiceActivity(
            manager: manager, lane: lane, config: config,
            dashboard: dashboard, smartTurn: smartTurn)
    }

    private init(
        manager: VadManager, lane: LiveLaneModel, config: LiveConfig,
        dashboard: LiveDashboard, smartTurn: SmartTurnDetectorRuntime?
    ) {
        self.manager = manager
        self.threshold = config.vadThreshold
        self.lane = lane
        self.config = config
        self.dashboard = dashboard
        self.smartTurn = smartTurn
    }

    func classify(_ audio: CapturedAudio) async throws -> Bool {
        let started = Date()
        let result = try await manager.processStreamingChunk(audio.samples, state: state, config: .default)
        state = result.state
        let above = result.probability >= threshold
        await dashboard.vadChunk(
            lane: lane, probability: result.probability, above: above,
            rms: Self.rms(audio.samples),
            inferenceMs: Date().timeIntervalSince(started) * 1000)

        guard let smartTurn else { return above }

        window.append(contentsOf: audio.samples)
        if window.count > 8 * 16_000 { window.removeFirst(window.count - 8 * 16_000) }

        let now = Date()
        let elapsed = lastTick.map { now.timeIntervalSince($0) } ?? 0
        lastTick = now

        if above {
            if decisionsThisRun > 0 {
                await dashboard.smartTurnResumed(lane: lane, heldSilence: realSilence)
            }
            turnOpen = true
            realSilence = 0
            decisionsThisRun = 0
            return true
        }
        guard turnOpen else { return false }
        realSilence += elapsed

        // The ceiling overrides the model, so a misprediction cannot hang the conversation.
        if realSilence >= config.smartTurnMaximumSeconds {
            await dashboard.smartTurnDecision(
                lane: lane, silence: realSilence, score: nil, timing: nil,
                verdict: .ceiling)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }

        guard realSilence >= config.turnEndSeconds else { return false }

        // A throw and an abstention both mean no opinion.
        guard let score = try? await smartTurn.completeness(window) else {
            // Abstention falls through to the silence rule, as `TieredTurnDetector` does.
            await dashboard.smartTurnDecision(
                lane: lane, silence: realSilence, score: nil, timing: nil, verdict: .abstained)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }
        let timing = await smartTurn.lastTiming
        decisionsThisRun += 1

        if score >= config.smartTurnThreshold {
            await dashboard.smartTurnDecision(
                lane: lane, silence: realSilence, score: score, timing: timing, verdict: .endTurn)
            turnOpen = false
            realSilence = 0
            decisionsThisRun = 0
            return false
        }

        await dashboard.smartTurnDecision(
            lane: lane, silence: realSilence, score: score, timing: timing,
            verdict: .keepListening(consecutive: decisionsThisRun))
        // Report speech to hold the turn open.
        return true
    }

    private static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        let sum = samples.reduce(Float(0)) { $0 + $1 * $1 }
        return (sum / Float(samples.count)).squareRoot()
    }
}

// MARK: - Streaming ASR adapters

actor LiveEouASR: StreamingTranscribing {
    private let manager: StreamingEouAsrManager

    init(config: LiveConfig) {
        manager = StreamingEouAsrManager(
            chunkSize: config.eouChunkSize, eouDebounceMs: config.eouDebounceMilliseconds)
    }

    func load() async throws {
        let root = MLModelConfigurationUtils.defaultModelsDirectory()
        try await ModelHub.download(.parakeetEou160, to: root)
        let directory = root.appendingPathComponent(Repo.parakeetEou160.folderName, isDirectory: true)
        try await manager.loadModels(from: directory)
    }

    func append(_ audio: CapturedAudio) async throws {
        guard let buffer = LiveAudioBuffer.pcmBuffer(for: audio) else { return }
        _ = try await manager.process(audioBuffer: buffer)
    }

    func volatileTranscript() async -> String {
        await manager.getPartialTranscript()
    }

    func confirmTranscript() async throws -> String {
        try await manager.finish()
    }

    func reset() async {
        await manager.reset()
    }
}

actor LiveParakeetASR: StreamingTranscribing {
    private let manager: SlidingWindowAsrManager

    init(config: LiveConfig) {
        manager = SlidingWindowAsrManager(config: config.slidingWindowConfig)
    }

    func load() async throws {
        let models = try await AsrModels.downloadAndLoad()
        try await manager.loadModels(models)
        try await manager.startStreaming()
    }

    func append(_ audio: CapturedAudio) async throws {
        guard let buffer = LiveAudioBuffer.pcmBuffer(for: audio) else { return }
        await manager.streamAudio(buffer)
    }

    func volatileTranscript() async -> String {
        let confirmed = await manager.confirmedTranscript
        let volatile = await manager.volatileTranscript
        return [confirmed, volatile].filter { !$0.isEmpty }.joined(separator: " ")
    }

    func confirmTranscript() async throws -> String {
        let text = await volatileTranscript()
        try await manager.reset()
        return text
    }

    func reset() async {
        try? await manager.reset()
    }
}

enum LiveAudioBuffer {
    static func pcmBuffer(for audio: CapturedAudio) -> AVAudioPCMBuffer? {
        guard !audio.samples.isEmpty,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate,
                channels: 1, interleaved: false),
              let buffer = AVAudioPCMBuffer(
                pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }
        buffer.frameLength = AVAudioFrameCount(audio.samples.count)
        channel.update(from: audio.samples, count: audio.samples.count)
        return buffer
    }
}

struct LiveSender: VoiceStreaming {
    func stream(_ httpRequest: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        let request = httpRequest.urlRequest
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await BicycleAuthorization.bytes(for: request)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        var body = Data()
                        for try await byte in bytes { body.append(byte) }
                        throw LiveSenderError.http(http.statusCode, String(decoding: body.prefix(1024), as: UTF8.self))
                    }
                    // A reply with no text delta looks like no reply one layer up; `VOICECHECK_LLM_TRACE=1` prints raw SSE lines.
                    let trace = ProcessInfo.processInfo.environment["VOICECHECK_LLM_TRACE"] == "1"
                    for try await line in bytes.lines {
                        if trace {
                            FileHandle.standardError.write(Data(
                                ("   sse| " + (line.isEmpty ? "<BLANK LINE>" : line) + "\n").utf8))
                        }
                        continuation.yield(line)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    enum LiveSenderError: LocalizedError {
        case http(Int, String)
        var errorDescription: String? {
            if case let .http(status, body) = self { return "HTTP \(status): \(body)" }
            return nil
        }
    }
}

// MARK: - Lane assembly

/// Resolved once, before any model loads, so a missing token fails fast.
struct LiveLLMSetup: Sendable {
    let sessionID: String
    let credential: VoiceCredential
    let context: VoiceContext.Assembled

    static func resolve(sessionID: String) throws -> LiveLLMSetup {
        guard let credential = VoiceCredential.resolve(
            repoPath: FileManager.default.currentDirectoryPath)
        else { throw LiveError.noCredential }
        return LiveLLMSetup(
            sessionID: sessionID,
            credential: credential,
            context: try VoiceContext(store: FactStore()).assemble(sessionID: sessionID))
    }
}

struct LiveLane: Sendable {
    let model: LiveLaneModel
    let pipeline: Pipeline

    static func build(
        model: LiveLaneModel, config: LiveConfig, dashboard: LiveDashboard,
        smartTurn: SmartTurnDetectorRuntime?, llm: LiveLLMSetup?
    ) async throws -> LiveLane {
        await dashboard.note("\(model.label) loading Silero VAD…")
        let classifier = try await LiveVoiceActivity.load(
            lane: model, config: config, dashboard: dashboard, smartTurn: smartTurn)
        if let runtime = smartTurn as? SmartTurnONNXRuntime {
            let warmStart = Date()
            await runtime.warmUp()
            await dashboard.note(String(
                format: "%@ Smart Turn v3 loaded in %.0f ms, warm-up inference %.0f ms"
                    + " (excluded from every timing below) — ONNX Runtime, CPU EP,"
                    + " CoreML EP deliberately off",
                model.label, runtime.loadMilliseconds, Date().timeIntervalSince(warmStart) * 1000))
        }

        await dashboard.note("\(model.label) loading ASR…")
        let loadStart = Date()
        let transcriber: any StreamingTranscribing
        switch model {
        case .eou:
            let asr = LiveEouASR(config: config)
            try await asr.load()
            transcriber = asr
        case .parakeet:
            let asr = LiveParakeetASR(config: config)
            try await asr.load()
            transcriber = asr
        }
        await dashboard.note(String(
            format: "%@ ASR ready in %.1fs", model.label, Date().timeIntervalSince(loadStart)))

        // Warm-up: keeps CoreML's first-inference setup out of time-to-first-partial.
        let warmupStart = Date()
        let silence = CapturedAudio(
            samples: [Float](repeating: 0, count: config.chunkSamples), sampleRate: 16_000)
        try? await transcriber.append(silence)
        _ = await transcriber.volatileTranscript()
        await transcriber.reset()
        await dashboard.note(String(
            format: "%@ warm-up inference %.0f ms (excluded from every timing below)",
            model.label, Date().timeIntervalSince(warmupStart) * 1000))

        var processors: [any FrameProcessor] = [
            VADProcessor(
                classifier: classifier,
                tuning: TurnDetectionTuning(
                    candidateSilence: config.turnEndSeconds,
                    maximumSilence: config.smartTurnMaximumSeconds)),
            ASRProcessor(transcriber: transcriber),
        ]

        if let llm {
            let assembled = llm.context
            // One store shared by both aggregators, so requests carry the model's replies too.
            let history = ConversationHistoryStore()
            processors.append(UserContextAggregator(store: history))
            processors.append(VoiceTurnNode(
                sender: LiveSender(), credential: llm.credential, context: { assembled }))
            // Cue markers out of the text before history reads it.
            processors.append(CueProcessor())
            // No speaker here: a reply is written when it is cut, marked unheard.
            let replies = SpokenReplyHistory(store: history)
            processors.append(AssistantContextAggregator(replies: replies))
            processors.append(SpeakerlessReplyCommit(replies: replies))
            await dashboard.note(String(
                format: "%@ LLM on — session %@, %d chars of context",
                model.label, llm.sessionID, assembled.prompt.count))
        }

        processors.append(LiveTap(lane: model, dashboard: dashboard))

        let pipeline = await Pipeline(processors: processors)
        await pipeline.start()
        return LiveLane(model: model, pipeline: pipeline)
    }
}
