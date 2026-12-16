import AVFoundation
import Base
import Runtime
import KnowledgeBase
import Perceive
import Compose
import CoreML
import FluidAudio
import Foundation

enum ASRAudioBuffer {
    static func pcmBuffer(for audio: CapturedAudio) -> AVAudioPCMBuffer? {
        guard !audio.samples.isEmpty,
              let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: audio.sampleRate,
                channels: 1, interleaved: false
              ),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(audio.samples.count)),
              let channel = buffer.floatChannelData?[0]
        else { return nil }

        buffer.frameLength = AVAudioFrameCount(audio.samples.count)
        channel.update(from: audio.samples, count: audio.samples.count)
        return buffer
    }
}

/// Safe only because the buffer is fully populated before wrapping and handed to exactly one operation.
struct ASRInferenceBuffer: @unchecked Sendable {
    let value: AVAudioPCMBuffer
}

// MARK: - EOU 120M (English only)

/// English only (see `ASRModelChoice.languageConsequence`).
actor EouStreamingASR: StreamingTranscribing, EouTurnBoundary {
    private let traceAdapterID = UUID().uuidString

    private let manager: StreamingEouAsrManager

    /// A `Task`, not a `Bool`: a flag set after the awaited load lets a second caller in.
    private var loadTask: Task<Void, Error>?

    private let inference = InferenceSerializer()

    /// Chunk size picks both the decode mode and the weights repository; they must match. Debounce stays 1280 ms so the setting compares chunk size alone.
    /// The manager's bare `MLModelConfiguration()` default runs on GPU; `.neuralEngine` supplies the library's usual configuration.
    init(
        chunkSize choice: StreamingChunkSizeChoice = .ms160,
        placement: ASRPlacementChoice = .neuralEngine
    ) {
        self.choice = choice
        manager = StreamingEouAsrManager(
            configuration: placement.mlConfiguration,
            chunkSize: choice.fluidChunkSize,
            eouDebounceMs: 1_280)
    }

    private let choice: StreamingChunkSizeChoice

    private func ensureLoaded() async throws {
        if let loadTask { return try await loadTask.value }
        let task = Task { [manager, choice] in
            let dir = try await SpeechModelManager.downloadStreamingEou(chunkSize: choice)
            try await manager.loadModels(from: dir)
        }
        loadTask = task
        do {
            try await task.value
        } catch {
            loadTask = nil
            throw error
        }
    }

    func prepare() async throws {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "prepare", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func append(_ audio: CapturedAudio) async throws {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "append", "adapter_id": traceAdapterID, "sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "duration_seconds": audio.sampleRate > 0 ? Double(audio.samples.count) / audio.sampleRate : 0, "chunk_size": String(describing: choice)])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
            guard let buffer = ASRAudioBuffer.pcmBuffer(for: audio) else { return }
            // Through the serializer: caller cancellation must not reach `manager.process`, and `reset()` must drain it.
            let buffered = ASRInferenceBuffer(value: buffer)
            try await inference.run { [manager] in
                // The return value is always empty; read the transcript via `getPartialTranscript()`.
                _ = try await manager.process(audioBuffer: buffered.value)
            }
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func volatileTranscript() async -> String {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "volatileTranscript", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        defer { ModelTrace.finish(traceID) }

        let text = await manager.getPartialTranscript()
        ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": false])
        return text
    }

    /// `finish()` does not clear the encoder caches or decoder state, so the tail of the last chunk leaks into the next turn as a phantom partial; reset after reading.
    func confirmTranscript() async throws -> String {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "confirmTranscript", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
            // Drain first: the turn's last chunk is often still inside `process`. One drain suffices; this actor holds across both calls.
            await inference.drain()
            let text = try await confirmAndResetTurn()
            ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": true])
            return text
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    // MARK: EouTurnBoundary

    func finishTurn() async throws -> String {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "finishTurn", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            let text = try await manager.finish()
            ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": true])
            return text
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func resetTurn() async {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "resetTurn", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        defer { ModelTrace.finish(traceID) }

        await manager.reset()
    }

    func partialTranscript() async -> String {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "partialTranscript", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        defer { ModelTrace.finish(traceID) }

        let text = await manager.getPartialTranscript()
        ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": false])
        return text
    }

    func reset() async {
        let traceID = ModelTrace.start(component: "asr.EouStreamingASR", input: ["model": "parakeet-realtime-eou-120m", "operation": "reset", "adapter_id": traceAdapterID, "chunk_size": String(describing: choice)])
        defer { ModelTrace.finish(traceID) }

        // Must drain first: a reset landing during a suspended prediction is overwritten by the resuming chunk's cache writes.
        await inference.drain()
        await manager.reset()
    }
}

// MARK: - Nemotron 3.5 Streaming (multilingual)

actor NemotronStreamingASR: StreamingTranscribing {
    private let traceAdapterID = UUID().uuidString

    private let manager: StreamingNemotronMultilingualAsrManager
    private let customDirectory: URL?
    private let chunkSize: NemotronChunkSizeChoice
    private let language: NemotronLanguageChoice
    private var loadTask: Task<Void, Error>?
    private let inference = InferenceSerializer()
    /// Non-empty only with the person's own keywords; a vocabulary forces FluidAudio's slower logits decoder.
    private let recognitionTerms: [String]

    init(
        customDirectory: URL? = nil,
        chunkSize: NemotronChunkSizeChoice = .ms2240,
        language: NemotronLanguageChoice = .automatic,
        placement: ASRPlacementChoice = .neuralEngine,
        recognitionTerms: [String] = []
    ) {
        self.customDirectory = customDirectory
        self.chunkSize = chunkSize
        self.language = language
        self.recognitionTerms = recognitionTerms
        manager = StreamingNemotronMultilingualAsrManager(
            configuration: placement.mlConfiguration)
    }

    private func ensureLoaded() async throws {
        if let loadTask { return try await loadTask.value }
        let customDirectory = customDirectory
        let chunkSize = chunkSize
        let language = language
        let recognitionTerms = recognitionTerms
        let task = Task { [manager] in
            // Before the load, so the terms bind to the tokenizer.
            if !recognitionTerms.isEmpty {
                await manager.setCustomVocabulary(recognitionTerms.map { CustomVocabularyTerm(text: $0) })
            }
            let directory: URL
            if let customDirectory {
                directory = customDirectory
            } else {
                directory = try await SpeechModelManager.downloadStreamingNemotron(chunkSize: chunkSize, language: language)
            }
            try await manager.loadModels(from: directory)
            await manager.setLanguage(language.languageCode)
            await manager.setForcedPrefix(language.usesForcedPrefix)
        }
        loadTask = task
        do {
            try await task.value
        } catch {
            loadTask = nil
            throw error
        }
    }

    func prepare() async throws {
        let traceID = ModelTrace.start(component: "asr.NemotronStreamingASR", input: ["model": "nemotron-3.5-streaming", "operation": "prepare", "adapter_id": traceAdapterID, "chunk_size": String(describing: chunkSize), "language": String(describing: language), "model_artifact": customDirectory?.path ?? "managed-model-cache"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func append(_ audio: CapturedAudio) async throws {
        let traceID = ModelTrace.start(component: "asr.NemotronStreamingASR", input: ["model": "nemotron-3.5-streaming", "operation": "append", "adapter_id": traceAdapterID, "sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "duration_seconds": audio.sampleRate > 0 ? Double(audio.samples.count) / audio.sampleRate : 0, "chunk_size": String(describing: chunkSize), "language": String(describing: language), "model_artifact": customDirectory?.path ?? "managed-model-cache"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
            guard let buffer = ASRAudioBuffer.pcmBuffer(for: audio) else { return }
            let buffered = ASRInferenceBuffer(value: buffer)
            try await inference.run { [manager] in
                _ = try await manager.process(audioBuffer: buffered.value)
            }
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func volatileTranscript() async -> String {
        let traceID = ModelTrace.start(component: "asr.NemotronStreamingASR", input: ["model": "nemotron-3.5-streaming", "operation": "volatileTranscript", "adapter_id": traceAdapterID, "chunk_size": String(describing: chunkSize), "language": String(describing: language), "model_artifact": customDirectory?.path ?? "managed-model-cache"])
        defer { ModelTrace.finish(traceID) }

        let text = await manager.getPartialTranscript()
        ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": false])
        return text
    }

    func confirmTranscript() async throws -> String {
        let traceID = ModelTrace.start(component: "asr.NemotronStreamingASR", input: ["model": "nemotron-3.5-streaming", "operation": "confirmTranscript", "adapter_id": traceAdapterID, "chunk_size": String(describing: chunkSize), "language": String(describing: language), "model_artifact": customDirectory?.path ?? "managed-model-cache"])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureLoaded()
            await inference.drain()
            let text = try await manager.finish()
            await manager.reset()
            ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": true])
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func reset() async {
        let traceID = ModelTrace.start(component: "asr.NemotronStreamingASR", input: ["model": "nemotron-3.5-streaming", "operation": "reset", "adapter_id": traceAdapterID, "chunk_size": String(describing: chunkSize), "language": String(describing: language), "model_artifact": customDirectory?.path ?? "managed-model-cache"])
        defer { ModelTrace.finish(traceID) }

        await inference.drain()
        await manager.reset()
    }
}

// MARK: - Parakeet 0.6B (25 languages)

actor ParakeetStreamingASR: StreamingTranscribing {
    private let traceAdapterID = UUID().uuidString

    /// Not `.default` (confirms nothing under 10 s). Chosen by `swift run VoiceCheck parakeetwindow` over 23 clips: 2.0 + 0.5 s at confidence 0.0 had the best WER (0.295).
    /// Confidence 0.0 because an unconfirmed window overwrites the previous one; this adapter has no reader to protect from rewrites.
    static let turnSized = SlidingWindowAsrConfig(
        chunkSeconds: 2.0,
        hypothesisChunkSeconds: 0.5,
        leftContextSeconds: 1.0,
        rightContextSeconds: 0.5,
        minContextForConfirmation: 0.5,
        confirmationThreshold: 0.0
    )

    private let manager: SlidingWindowAsrManager
    private var loadTask: Task<Void, Error>?
    private var streamingStarted = false

    init(config: SlidingWindowAsrConfig = ParakeetStreamingASR.turnSized) {
        manager = SlidingWindowAsrManager(config: config)
    }

    /// `finish()` ends the input stream permanently, so stream once and `reset()` between turns.
    private func ensureReady() async throws {
        if let loadTask {
            try await loadTask.value
        } else {
            let task = Task { [manager] in
                try await manager.loadModels(to: nil)
            }
            loadTask = task
            do {
                try await task.value
            } catch {
                loadTask = nil
                throw error
            }
        }
        guard !streamingStarted else { return }
        try await manager.startStreaming()
        streamingStarted = true
    }

    func prepare() async throws {
        let traceID = ModelTrace.start(component: "asr.ParakeetStreamingASR", input: ["model": "parakeet-0.6b-sliding-window", "operation": "prepare", "adapter_id": traceAdapterID])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureReady()
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func append(_ audio: CapturedAudio) async throws {
        let traceID = ModelTrace.start(component: "asr.ParakeetStreamingASR", input: ["model": "parakeet-0.6b-sliding-window", "operation": "append", "adapter_id": traceAdapterID, "sample_count": audio.samples.count, "sample_rate": audio.sampleRate, "duration_seconds": audio.sampleRate > 0 ? Double(audio.samples.count) / audio.sampleRate : 0])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureReady()
            guard let buffer = ASRAudioBuffer.pcmBuffer(for: audio) else { return }
            await manager.streamAudio(buffer)
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    func volatileTranscript() async -> String {
        let traceID = ModelTrace.start(component: "asr.ParakeetStreamingASR", input: ["model": "parakeet-0.6b-sliding-window", "operation": "volatileTranscript", "adapter_id": traceAdapterID])
        defer { ModelTrace.finish(traceID) }

        let confirmed = await manager.confirmedTranscript
        let volatile = await manager.volatileTranscript
        let text = [confirmed, volatile].filter { !$0.isEmpty }.joined(separator: " ")
        ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": false])
        return text
    }

    func confirmTranscript() async throws -> String {
        let traceID = ModelTrace.start(component: "asr.ParakeetStreamingASR", input: ["model": "parakeet-0.6b-sliding-window", "operation": "confirmTranscript", "adapter_id": traceAdapterID])
        var traceError: String?
        defer { ModelTrace.finish(traceID, error: traceError) }
        do {
            try await ensureReady()
            let text = await settledTranscript()
            try await manager.reset()
            ModelTrace.event(traceID, stage: "output", data: ["text": text, "final": true])
            return text
        } catch {
            traceError = String(describing: error)
            throw error
        }
    }

    /// Waits (≤600 ms) for the background decoder to stop changing the transcript; reading immediately races it. Empty reads are not treated as stable.
    private func settledTranscript() async -> String {
        let pollNanoseconds: UInt64 = 60_000_000        // 60 ms
        let maximumPolls = 10                           // → 600 ms ceiling
        var previous = await volatileTranscript()
        var stableReads = 0

        for _ in 0..<maximumPolls {
            if Task.isCancelled { return previous }
            try? await Task.sleep(nanoseconds: pollNanoseconds)
            let now = await volatileTranscript()
            if now == previous, !now.isEmpty {
                stableReads += 1
                if stableReads >= 2 { return now }
            } else {
                stableReads = 0
                previous = now
            }
        }
        return previous
    }

    func reset() async {
        let traceID = ModelTrace.start(component: "asr.ParakeetStreamingASR", input: ["model": "parakeet-0.6b-sliding-window", "operation": "reset", "adapter_id": traceAdapterID])
        defer { ModelTrace.finish(traceID) }

        do {
            try await manager.reset()
        } catch {
            ModelTrace.event(traceID, stage: "error", data: ["error": String(describing: error)])
        }
    }
}

/// Here, not on the enum: `CanvasCore` must not import FluidAudio.
extension StreamingChunkSizeChoice {
    var fluidChunkSize: StreamingChunkSize {
        switch self {
        case .ms160: return .ms160
        case .ms320: return .ms320
        case .ms1280: return .ms1280
        }
    }
}

extension ASRPlacementChoice {
    var mlConfiguration: MLModelConfiguration {
        switch self {
        case .scheduler: return MLModelConfiguration()
        case .neuralEngine:
            return MLModelConfigurationUtils.defaultConfiguration(
                computeUnits: .cpuAndNeuralEngine)
        }
    }
}

// MARK: - Bicycle Cloud (Deepgram Flux)

struct BicycleTranscriptionWebSocketOpener: BicycleTranscriptionSocketOpening {
    func openTranscriptionSocket() -> (any BicycleTranscriptionSocket)? {
        guard let endpoint = BicycleCloudStreamingASR.endpoint(baseURL: FastMode.baseURL) else {
            return nil
        }
        // A refused handshake refreshes the token and reopens once.
        return BicycleTranscriptionWebSocket(connection: URLSessionWebSocketConnector().connect(
            url: endpoint, protocols: [BicycleCloudStreamingASR.subprotocol]))
    }

    /// `keyterms` is sent once in `session.start`. Lists are cut to `fluxKeytermTokenBudget`: Deepgram refuses sessions over 500 tokens.
    static func makeStreamingASR(
        keyterms: [String]? = nil,
        confirmBudget: Duration = .milliseconds(300)
    ) -> BicycleCloudStreamingASR {
        BicycleCloudStreamingASR(
            opener: BicycleTranscriptionWebSocketOpener(),
            keyterms: VoiceTranscriptionVocabulary.fluxKeyterms(
                keyterms ?? VoiceTranscriptionVocabulary.recognitionTerms(
                    userKeywords: AppSettings.recognitionKeywords, projectTerms: []).fluxTerms),
            confirmBudget: confirmBudget)
    }
}

private struct BicycleTranscriptionWebSocket: BicycleTranscriptionSocket {
    let connection: any WebSocketConnection

    func send(text: String) async throws {
        try await connection.send(text: text)
    }

    func send(binary: Data) async throws {
        try await connection.send(binary: binary)
    }

    func receive() async throws -> BicycleSocketMessage {
        try await connection.receive()
    }

    func close(normally: Bool) {
        connection.close(normally: normally)
    }
}

/// `prepare()` does nothing, so choosing Bicycle Cloud opens no socket at launch.
struct BicycleCloudDictationTranscriber: SpeechTranscribing {
    func transcribe(_ audio: CapturedAudio) async throws -> String {
        let asr = BicycleTranscriptionWebSocketOpener.makeStreamingASR(confirmBudget: .seconds(3))
        do {
            try await asr.prepare()
            // 80 ms frames, the size Flux is tuned for.
            let frame = 1_280 * max(1, Int((audio.sampleRate / 16_000).rounded()))
            var start = 0
            while start < audio.samples.count {
                let end = min(start + frame, audio.samples.count)
                try await asr.append(CapturedAudio(
                    samples: Array(audio.samples[start..<end]), sampleRate: audio.sampleRate))
                start = end
            }
            let text = try await asr.confirmTranscript()
            await asr.close()
            return text
        } catch {
            await asr.close()
            throw error
        }
    }
}
