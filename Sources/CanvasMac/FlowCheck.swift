import AVFoundation
import Base
import Runtime
import KnowledgeBase
import Perceive
import Stage
import EchoKit
import Work
import Foundation

// `swift run CanvasMac flow`: drives a real WAV through the real `VoicePipelineFactory.build` and asserts a NON-EMPTY transcript at the ASR row.
// Lives in the app binary because no other target can import the factory. Only the microphone and the dispatcher are substituted.
enum FlowCheck {

    // MARK: - Entry

    static func run(arguments: [String]) async -> Int32 {
        let config: FlowConfig
        do {
            config = try FlowConfig.parse(arguments)
        } catch let error as FlowConfigError {
            if case .helpRequested = error {
                print(FlowConfig.usage)
                return 0
            }
            print("FAIL — \(error.message)")
            print("\n\(FlowConfig.usage)")
            return 1
        } catch {
            print("FAIL — \(error)")
            return 1
        }

        guard FileManager.default.fileExists(atPath: config.fixture.path) else {
            print("FAIL — fixture not found: \(config.fixture.path)")
            return 1
        }

        // Checked before any model loads: a run that cannot answer is not worth twenty seconds of CoreML compilation.
        guard VoiceCredential.resolve(repoPath: config.repoPath) != nil else {
            print("""
            FAIL — no LLM credential, so the LLM leg of this check cannot run.

            The chain got: nowhere. `VoicePipelineFactory.build` throws on a
            missing credential before it touches the microphone, so no stage
            was exercised at all — not even the ASR row this check exists for.

            Add CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY to \
            \(config.repoPath)/.env (or export it) and run again.
            """)
            return 1
        }

        print(config.banner())
        print("")

        var results: [FlowRunResult] = []
        for combination in config.combinations {
            let result = await runOne(combination: combination, config: config)
            results.append(result)
            print("")
        }

        printMatrix(results, expected: config.expectedTranscript)
        return results.allSatisfy(\.audit.passed) ? 0 : 1
    }

    // MARK: - One combination

    private static func runOne(combination: FlowCombination, config: FlowConfig) async -> FlowRunResult {
        print("──────────────────────────────────────────────────────────────")
        print("▶ \(combination.label)")
        print("──────────────────────────────────────────────────────────────")

        let recorder = FlowRecorder()

        // Smart Turn and the candidate window must be set together, or the classifier is never consulted early.
        let vad: (any VoiceActivityClassifying)?
        let confirmer: (any TurnConfirming)?
        let turnDetectionTier: TurnDetectionTier
        let turnTuning: TurnDetectionTuning
        if combination.smartTurn {
            guard let modelPath = config.smartTurnModel else {
                let note = "no --smart-turn model path was given"
                print("  SKIPPED — \(note)")
                return FlowRunResult(
                    combination: combination,
                    audit: VoiceFlowAudit(ledger: VoiceFlowLedger(), expectedTranscript: config.expectedTranscript),
                    notes: [note], skipped: true)
            }
            do {
                let tuning = SmartTurnHold.Tuning()
                let smartTurn = try await SmartTurnVoiceActivity.load(modelPath: modelPath)
                vad = smartTurn
                confirmer = smartTurn
                turnDetectionTier = .two
                turnTuning = TurnDetectionTuning(
                    candidateSilence: tuning.candidateSilence,
                    maximumSilence: tuning.maximumSilence)
                print(String(
                    format: "  Smart Turn ON — candidate %.0f ms, ceiling %.0f ms",
                    tuning.candidateSilence * 1000, tuning.maximumSilence * 1000))
            } catch {
                let note = "Smart Turn model failed to load — \(error.localizedDescription)"
                print("  SKIPPED — \(note)")
                return FlowRunResult(
                    combination: combination,
                    audit: VoiceFlowAudit(ledger: VoiceFlowLedger(), expectedTranscript: config.expectedTranscript),
                    notes: [note], skipped: true)
            }
        } else {
            vad = nil                                       // `build` loads the real Silero
            confirmer = nil
            turnDetectionTier = .three
            turnTuning = TurnDetectionTuning(candidateSilence: 0.9)
            print("  Smart Turn OFF — flat 900 ms candidate window")
        }

        let speechPlayer: any UtterancePlaying
        switch config.ttsEngine {
        case .system:
            speechPlayer = SystemUtterancePlayer()
        case .pocket, .bicycle:
            let fallback = FallbackUtterancePlayer(
                system: SystemUtterancePlayer(),
                pocket: PocketTtsUtterancePlayer(),
                engine: { config.ttsEngine })
            fallback.setOnFallback { message in
                Task { await recorder.note("TTS fell back: \(message)") }
            }
            speechPlayer = fallback
            print("  TTS engine: \(config.ttsEngine.displayName) (falls back to the system voice if unavailable)")
        }

        let pipeline: Pipeline
        do {
            pipeline = try await VoicePipelineFactory.build(
                sessionID: config.sessionID,
                repoPath: config.repoPath,
                asrChoice: combination.asr,
                microphone: SilentCapture(),
                sender: URLSessionSender(),
                speechPlayer: speechPlayer,
                dispatcher: RecordingDispatcher(recorder: recorder),
                vad: vad,
                confirmer: confirmer,
                turnDetectionTier: turnDetectionTier,
                turnTuning: turnTuning,
                onFatalError: { message in
                    Task { await recorder.note("FATAL from MicrophoneSource: \(message)") }
                },
                tap: { stage in
                    guard let position = FlowTap.stage(forFactoryStage: stage) else { return nil }
                    return FlowTap(stage: position, recorder: recorder)
                }
            ).pipeline
        } catch {
            let note = "VoicePipelineFactory.build threw — \(error.localizedDescription)"
            print("  FAILED TO BUILD — \(note)")
            return FlowRunResult(
                combination: combination,
                audit: VoiceFlowAudit(ledger: VoiceFlowLedger(), expectedTranscript: config.expectedTranscript),
                notes: [note], skipped: false)
        }

        print("  models loading / pipeline starting…")
        await pipeline.start()

        do {
            try await feed(config.fixture, into: pipeline)
        } catch {
            await recorder.note("could not read the fixture — \(error.localizedDescription)")
        }

        // Wait on the terminal `OutcomeFrame`: `Pipeline.stop()` bounds its teardown at 2 s and would cancel the reply.
        let settled = await recorder.waitForTerminalOutcome(timeout: config.timeout)
        if !settled {
            await recorder.note(String(
                format: "no terminal OutcomeFrame within %.0f s — the run was cut short here",
                config.timeout))
        }

        await pipeline.stop()

        let ledger = await recorder.ledger
        let notes = await recorder.notes
        let audit = VoiceFlowAudit(ledger: ledger, expectedTranscript: config.expectedTranscript)
        printRows(audit)
        for note in notes { print("  note: \(note)") }

        if ProcessInfo.processInfo.environment["CANVAS_FLOW_TRACE"] == "1" {
            print("  ── every sighting ──")
            for sighting in ledger.sightings where sighting.frame != "AudioFrame" {
                let text = sighting.text.isEmpty ? "" : "  \"\(sighting.text)\""
                print("    \(pad(sighting.stage.rawValue, 12))\(sighting.frame)\(text)")
            }
        }

        return FlowRunResult(combination: combination, audit: audit, notes: notes, skipped: false)
    }

    // MARK: - Feeding the fixture

    /// Paced on the wall clock: `streamAudio` is fire-and-forget, so CPU-speed feeding reads the transcript before the decoder sees it.
    private static func feed(_ url: URL, into pipeline: Pipeline) async throws {
        let samples = try FlowAudioFile.samples(of: url)
        let chunkSamples = MicrophoneCapture.continuousChunkSamples   // 4096 = 256 ms @ 16 kHz
        let chunkDuration = Double(chunkSamples) / 16_000.0
        let audioChunks = (samples.count + chunkSamples - 1) / chunkSamples
        let tailChunks = Int(2.0 / chunkDuration)

        print(String(
            format: "  feeding %.2f s of audio as %d chunks + %d chunks of tail silence",
            Double(samples.count) / 16_000, audioChunks, tailChunks))

        let started = Date()
        for index in 0..<(audioChunks + tailChunks) {
            let deadline = started.addingTimeInterval(Double(index) * chunkDuration)
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }

            var chunk: [Float]
            if index < audioChunks {
                let start = index * chunkSamples
                let end = min(start + chunkSamples, samples.count)
                chunk = Array(samples[start..<end])
                // Zero-padded: `VadManager` pads a short chunk with its last sample, which reads as energy.
                if chunk.count < chunkSamples {
                    chunk.append(contentsOf: [Float](repeating: 0, count: chunkSamples - chunk.count))
                }
            } else {
                chunk = [Float](repeating: 0, count: chunkSamples)
            }

            await pipeline.push(AudioFrame(audio: CapturedAudio(samples: chunk, sampleRate: 16_000)))
        }
    }

    // MARK: - Reporting

    /// `String(format: "%-12@")` ignores the width flag on this platform.
    private static func pad(_ text: String, _ width: Int) -> String {
        text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
    }

    private static func printRows(_ audit: VoiceFlowAudit) {
        for row in audit.rows {
            let mark = row.result.isMet ? "PASS" : "STOP"
            print("  \(mark)  \(pad(row.stage.rawValue, 12))\(row.requirement) — \(row.result.detail)")
        }
    }

    private static func printMatrix(_ results: [FlowRunResult], expected: String) {
        print("══════════════════════════════════════════════════════════════")
        print("MATRIX — fixture expects: \"\(expected)\"")
        print("══════════════════════════════════════════════════════════════")
        print("\(pad("ASR", 10))\(pad("SmartTurn", 11))\(pad("chain", 10))stopped at / transcript")
        for result in results {
            let chain: String
            let detail: String
            if result.skipped {
                chain = "skipped"
                detail = result.notes.first ?? ""
            } else if result.audit.passed {
                chain = "COMPLETE"
                detail = "\"\(result.audit.transcript)\""
            } else {
                chain = "stopped"
                let stage = result.audit.stoppedAt?.rawValue ?? "?"
                let reason = result.audit.rows.first { !$0.result.isMet }?.result.detail ?? ""
                detail = "\(stage): \(reason)"
            }
            print(pad(result.combination.asrLabel, 10)
                + pad(result.combination.smartTurn ? "on" : "off", 11)
                + pad(chain, 10) + detail)
        }
    }
}

// MARK: - The speech-only check

// `swift run CanvasMac speak`: SpeechChunker → SpeechQueue → FallbackUtterancePlayer under an in-process CPU load (`yes` by default).
enum SpeakCheck {

    /// Several sentences: the chunker cuts on sentence boundaries.
    private static let defaultReply = """
    The last turn rewrote the speech queue so that it reports what it is \
    doing. It now records every utterance as it is enqueued, when its first \
    sample reaches the device, and how deep the queue was at that moment. \
    The player counts the buffers it hands to the audio node and the buffers \
    the node reports back as played. When those two counts meet while more \
    audio is still being generated, the device has run out of sound to play, \
    and that is written down as an underrun.
    """

    static func run(arguments: [String]) async -> Int32 {
        var engine: TTSEngineChoice?
        var load = 0
        var reply = defaultReply
        var deltaMilliseconds = 60
        var loadCommand = ["/usr/bin/yes"]
        var kind = PlaybackKind.reply
        /// The route is decided when an utterance starts, so only a second utterance can show the policy switching engines.
        var thenAnnounce = false
        var echoReference = false
        var index = 0
        while index < arguments.count {
            let flag = arguments[index]
            func next() -> String? {
                index += 1
                return index < arguments.count ? arguments[index] : nil
            }
            switch flag {
            case "--engine":
                switch next() {
                case "pocket": engine = .pocket
                case "system": engine = .system
                case "saral": engine = .bicycle
                default: print("FAIL — --engine wants pocket | system | saral"); return 1
                }
            case "--load":
                guard let raw = next(), let count = Int(raw), count >= 0 else {
                    print("FAIL — --load wants a non-negative integer"); return 1
                }
                load = count
            case "--reply":
                guard let text = next() else { print("FAIL — --reply wants text"); return 1 }
                reply = text
            case "--load-command":
                guard let raw = next() else { print("FAIL — --load-command wants a command"); return 1 }
                loadCommand = raw.split(separator: " ").map(String.init)
            case "--announce":
                kind = .announcement
            case "--then-announce":
                thenAnnounce = true
            case "--echo-reference":
                echoReference = true
            case "--delta-ms":
                guard let raw = next(), let ms = Int(raw), ms >= 0 else {
                    print("FAIL — --delta-ms wants a non-negative integer"); return 1
                }
                deltaMilliseconds = ms
            case "--help", "-h":
                print(usage)
                return 0
            default:
                print("FAIL — unknown flag \(flag)")
                print("\n\(usage)")
                return 1
            }
            index += 1
        }

        let settings = AppSettings.current
        let chosen = engine ?? settings.ttsEngine

        print("Canvas speak check — SpeechChunker → SpeechQueue → FallbackUtterancePlayer")
        print("  engine       \(chosen == .pocket ? "PocketTTS" : chosen == .bicycle ? "Bicycle Cloud" : "system voice")"
            + (engine == nil ? " (from voice-tuning.json)" : " (forced)"))
        print("  granularity  \(settings.speechGranularity)")
        print("  kind         \(kind.rawValue)"
            + (kind == .announcement ? " (falls back to the system voice under contention)" : ""))
        print("  reply        \(reply.count) characters")
        print("  LLM pacing   one delta every \(deltaMilliseconds) ms")
        print("  background   \(load) × `\(loadCommand.joined(separator: " "))`"
            + (load > 0 ? " (\(ProcessInfo.processInfo.activeProcessorCount) cores available)" : ""))
        print("  traces       \(SpeechTrace.enabled ? "on" : "OFF — rerun with CANVAS_TRACE=1")")
        print("")

        let pocket = PocketTtsUtterancePlayer()
        let bicycle = BicycleCloudUtterancePlayer()
        let player = FallbackUtterancePlayer(
            system: SystemUtterancePlayer(), pocket: pocket, bicycle: bicycle, engine: { chosen })
        player.setOnFallback { message in print("  note: \(message)") }
        let bus = echoReference ? EchoReferenceBus() : nil
        pocket.useEchoReference(bus)
        bicycle.useEchoReference(bus)
        if chosen == .bicycle {
            bicycle.beginConversation(voice: settings.ttsVoice)
            try? await Task.sleep(nanoseconds: 2_000_000_000)
        }

        if chosen == .pocket {
            print("  loading PocketTTS models…")
            let loadStart = Date()
            do {
                try await player.prepareForConversation()
            } catch {
                print("FAIL — PocketTTS did not become ready: \(error.localizedDescription)")
                return 1
            }
            print(String(format: "  ready in %.1fs", Date().timeIntervalSince(loadStart)))
        }

        // After the model load, so the cold start stays out of a steady-state measurement.
        let spinners = startLoad(load, command: loadCommand)
        defer { for spinner in spinners where spinner.isRunning { spinner.terminate() } }
        if !spinners.isEmpty {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }

        let speaker = QueueSpeaker(queue: SpeechQueue(player: player))
        let speechKind: SpeechKind = kind == .announcement ? .announcement(.waitForPause) : .reply
        var chunker = SpeechChunker(settings: settings)

        // Wall-clock pacing: CPU-speed deltas would fill the queue and hide starvation.
        let started = Date()
        var emitted = 0
        for delta in deltas(of: reply) {
            let deadline = started.addingTimeInterval(
                Double(emitted) * Double(deltaMilliseconds) / 1000)
            let wait = deadline.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            emitted += 1
            for chunk in chunker.accept(delta) {
                await speaker.speak(chunk, as: speechKind)
            }
        }
        if let tail = chunker.flush() { await speaker.speak(tail, as: speechKind) }

        await speaker.finishReply()
        await speaker.waitUntilIdle()
        print(String(format: "\n  reply spoken in %.2fs wall clock", Date().timeIntervalSince(started)))
        if let bus {
            var chunks = 0, referenceHops = 0
            while let far = bus.takeReferenceOrSilence(hops: 16, holdForLateReference: false),
                  far.referenceHops > 0 {
                chunks += 1
                referenceHops += far.referenceHops
            }
            print(String(format: "  echo reference: %d hops (%.2fs at 16 kHz) on the bus in %d chunks",
                         referenceHops, Double(referenceHops) * 0.016, chunks))
        }
        if chosen == .bicycle { bicycle.endConversation() }

        if thenAnnounce {
            print("\n  contended after the reply: \(pocket.contention.isContended())")
            await speaker.start(Utterance("That work finished."), as: .announcement(.waitForPause))
            await speaker.waitUntilIdle()
        }
        return 0
    }

    private static func deltas(of reply: String) -> [String] {
        var out: [String] = []
        var current = ""
        for character in reply {
            current.append(character)
            if current.count == 6 { out.append(current); current = "" }
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    private static func startLoad(_ count: Int, command: [String]) -> [Process] {
        guard count > 0, let executable = command.first else { return [] }
        return (0..<count).compactMap { _ in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = Array(command.dropFirst())
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            return process
        }
    }

    static let usage = """
    swift run CanvasMac speak [options]

      --engine pocket|system|saral  which TTS engine (default: whatever voice-tuning.json says)
      --echo-reference        attach a LocalVQE reference bus and report what reached it
      --load <n>              spawn n background processes for the duration of the reply
      --load-command "<argv>" what each one runs (default: /usr/bin/yes, a bare CPU spinner).
                              Give it something the app really spawns — a compiler, a
                              headless run — when the question is whether CPU alone is enough.
      --announce              speak it as an ANNOUNCEMENT rather than a reply. Announcements
                              step aside to the system voice when PocketTTS has starved
                              recently; replies keep the voice the person chose.
      --then-announce         after the main utterance, speak one short announcement in the
                              same process. This is what shows the contention policy
                              switching engines — a single utterance cannot.
      --reply "<text>"        what to say (default: a short paragraph)
      --delta-ms <n>          milliseconds between simulated LLM deltas (default: 60)

    Set CANVAS_TRACE=1 to get the audio-path trace this check exists to produce.
    """
}

// MARK: - The tap

/// Always `.pass`: a tap that consumed anything would change what it measures.
actor FlowTap: FrameProcessor {
    private let stage: VoiceFlowLedger.Stage
    private let recorder: FlowRecorder

    init(stage: VoiceFlowLedger.Stage, recorder: FlowRecorder) {
        self.stage = stage
        self.recorder = recorder
    }

    /// `userContext` and `llm` are separate because `LLMProcessor` consumes `LLMRequestFrame`; likewise `SpeakerSink` consumes `TTSTextFrame`.
    static func stage(forFactoryStage name: String) -> VoiceFlowLedger.Stage? {
        switch name {
        case "microphone": return .microphone
        case "vad": return .vad
        case "asr": return .asr
        case "userContext": return .llmRequest
        case "cue": return .llmResponse
        case "chunker": return .chunker
        case "speaker": return .speaker
        case "outcomeGate": return .trace
        default: return nil
        }
    }

    func process(_ frame: any Frame, push: Push) async -> FrameDisposition {
        await recorder.record(stage: stage, frame: frame)
        return .pass
    }
}

// MARK: - The recorder

actor FlowRecorder {
    private(set) var ledger = VoiceFlowLedger()
    private(set) var notes: [String] = []
    private var terminalOutcomes = 0

    func note(_ message: String) {
        notes.append(message)
    }

    func record(stage: VoiceFlowLedger.Stage, frame: any Frame) {
        let described = Self.describe(frame)
        ledger.record(stage: stage, frame: described.name, text: described.text)
        if stage == .trace, described.name == "OutcomeFrame" { terminalOutcomes += 1 }
    }

    /// Polled rather than a stored continuation: resuming one from `record` mid-delivery risks a hang.
    func waitForTerminalOutcome(timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if terminalOutcomes > 0 {
                // Grace period: `TTSStoppedFrame` follows the last `SpokenTextFrame`.
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                return true
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return false
    }

    private static func describe(_ frame: any Frame) -> (name: String, text: String) {
        switch frame {
        case is AudioFrame: return ("AudioFrame", "")
        case is UserStartedSpeakingFrame: return ("UserStartedSpeakingFrame", "")
        case let stop as UserStoppedSpeakingFrame: return ("UserStoppedSpeakingFrame", "\(stop.reason)")
        case let interim as InterimTranscriptionFrame: return ("InterimTranscriptionFrame", interim.text)
        case let final as TranscriptionFrame: return ("TranscriptionFrame", final.text)
        case let request as LLMRequestFrame:
            return ("LLMRequestFrame", request.messages.last?.text ?? "")
        case is LLMResponseStartFrame: return ("LLMResponseStartFrame", "")
        case let delta as LLMTextFrame: return ("LLMTextFrame", delta.delta)
        case let end as LLMResponseEndFrame: return ("LLMResponseEndFrame", end.stopReason ?? "")
        case let tts as TTSTextFrame: return ("TTSTextFrame", tts.chunk.text)
        case is TTSStartedFrame: return ("TTSStartedFrame", "")
        case let spoken as SpokenTextFrame: return ("SpokenTextFrame", spoken.text)
        case is TTSStoppedFrame: return ("TTSStoppedFrame", "")
        case let request as DispatchRequestFrame: return ("DispatchRequestFrame", request.brief)
        case let confirmation as ConfirmationRequestFrame:
            return ("ConfirmationRequestFrame", confirmation.brief)
        case let dispatch as DispatchFrame: return ("DispatchFrame", dispatch.brief)
        case let outcome as OutcomeFrame: return ("OutcomeFrame", "\(outcome.outcome)")
        case let state as StateFrame: return ("StateFrame", "\(state.state)")
        case let error as ErrorFrame: return ("ErrorFrame", error.message)
        default: return (String(describing: type(of: frame)), "")
        }
    }
}

// MARK: - Substituted seams

/// Opens no device: the fixture pushed at the head is the only audio, so the ASR row does not measure the room.
struct SilentCapture: ContinuousAudioCapturing {
    func startContinuousCapture(
        onChunk: @escaping @Sendable (CapturedAudio) -> Void,
        onFatalError: @escaping @Sendable (String) -> Void
    ) throws {}
    func stopContinuousCapture() {}
}

/// Records instead of dispatching, so a run never writes into a real agent session.
struct RecordingDispatcher: VoiceDispatching {
    let recorder: FlowRecorder

    func dispatch(_ confirmed: ConfirmedBrief) async throws {
        let recorder = self.recorder
        let brief = confirmed.brief
        Task { await recorder.note("dispatch requested (not sent): \"\(brief)\"") }
    }
}

// MARK: - Audio

enum FlowAudioFile {
    enum ReadError: LocalizedError {
        case unreadable(URL)
        case conversionFailed(String)

        var errorDescription: String? {
            switch self {
            case let .unreadable(url): return "could not open \(url.lastPathComponent)"
            case let .conversionFailed(reason): return "could not convert to 16 kHz mono — \(reason)"
            }
        }
    }

    /// 16 kHz mono: the only rate `VadManager` and both ASR models accept.
    static func samples(of url: URL) throws -> [Float] {
        guard let file = try? AVAudioFile(forReading: url) else { throw ReadError.unreadable(url) }
        let sourceFormat = file.processingFormat

        guard let buffer = AVAudioPCMBuffer(
            pcmFormat: sourceFormat, frameCapacity: AVAudioFrameCount(file.length)
        ) else { throw ReadError.unreadable(url) }
        try file.read(into: buffer)

        if sourceFormat.sampleRate == 16_000, sourceFormat.channelCount == 1 {
            guard let channel = buffer.floatChannelData?[0] else { throw ReadError.unreadable(url) }
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        guard let target = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false
        ), let converter = AVAudioConverter(from: sourceFormat, to: target) else {
            throw ReadError.conversionFailed("no converter from \(sourceFormat)")
        }

        let ratio = 16_000 / sourceFormat.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1_024
        guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw ReadError.conversionFailed("could not allocate the output buffer")
        }

        var supplied = false
        var conversionError: NSError?
        converter.convert(to: converted, error: &conversionError) { _, status in
            if supplied {
                status.pointee = .endOfStream
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return buffer
        }
        if let conversionError { throw ReadError.conversionFailed(conversionError.localizedDescription) }
        guard let channel = converted.floatChannelData?[0] else {
            throw ReadError.conversionFailed("no output channel")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }
}

// MARK: - Configuration

struct FlowCombination: Sendable {
    let asr: VoicePipelineFactory.ASRChoice
    let smartTurn: Bool

    var asrLabel: String {
        switch asr {
        case .englishOnlyFast: return "EOU"
        case .multilingual: return "Parakeet"
        case .nemotronMultilingual: return "Nemotron"
        case .bicycleCloud: return "Bicycle Cloud"
        }
    }

    var label: String { "ASR \(asrLabel)  ·  Smart Turn \(smartTurn ? "on" : "off")" }
}

struct FlowRunResult: Sendable {
    let combination: FlowCombination
    let audit: VoiceFlowAudit
    let notes: [String]
    let skipped: Bool
}

enum FlowConfigError: Error {
    case helpRequested
    case missingValue(String)
    case badValue(String, String, String)
    case unknownFlag(String)

    var message: String {
        switch self {
        case .helpRequested: return "help"
        case let .missingValue(flag): return "\(flag) needs a value"
        case let .badValue(flag, given, expected): return "\(flag) got \"\(given)\", expected \(expected)"
        case let .unknownFlag(flag): return "unknown flag \(flag)"
        }
    }
}

struct FlowConfig: Sendable {
    /// A short clip on purpose: the defect hides on clips of ten seconds or longer.
    var fixture = URL(fileURLWithPath: "Tests/Fixtures/tc1/03-short-fluent.wav")
    var expectedTranscript = "what did the last turn do"
    var sessionID = "flow-check"
    var repoPath = FileManager.default.currentDirectoryPath
    var smartTurnModel: URL?
    var ttsEngine: TTSEngineChoice = .system
    var timeout: TimeInterval = 90
    var only: [FlowCombination] = []

    var combinations: [FlowCombination] {
        guard only.isEmpty else { return only }
        return [
            FlowCombination(asr: .englishOnlyFast, smartTurn: false),
            FlowCombination(asr: .englishOnlyFast, smartTurn: true),
            FlowCombination(asr: .multilingual, smartTurn: false),
            FlowCombination(asr: .multilingual, smartTurn: true),
        ]
    }

    static func parse(_ args: [String]) throws -> FlowConfig {
        var config = FlowConfig()
        var asrOnly: VoicePipelineFactory.ASRChoice?
        var smartTurnOnly: Bool?
        var index = 0
        func next(_ flag: String) throws -> String {
            index += 1
            guard index < args.count else { throw FlowConfigError.missingValue(flag) }
            return args[index]
        }

        while index < args.count {
            let flag = args[index]
            switch flag {
            case "--fixture":
                config.fixture = URL(fileURLWithPath: try next(flag))
            case "--expect":
                config.expectedTranscript = try next(flag)
            case "--session":
                config.sessionID = try next(flag)
            case "--repo":
                config.repoPath = try next(flag)
            case "--smart-turn":
                config.smartTurnModel = URL(fileURLWithPath: try next(flag))
            case "--tts":
                let raw = try next(flag)
                switch raw {
                case "system": config.ttsEngine = .system
                case "pocket": config.ttsEngine = .pocket
                default: throw FlowConfigError.badValue(flag, raw, "system | pocket")
                }
            case "--asr":
                let raw = try next(flag)
                switch raw {
                case "eou": asrOnly = .englishOnlyFast
                case "parakeet": asrOnly = .multilingual
                default: throw FlowConfigError.badValue(flag, raw, "eou | parakeet")
                }
            case "--turn":
                let raw = try next(flag)
                switch raw {
                case "on": smartTurnOnly = true
                case "off": smartTurnOnly = false
                default: throw FlowConfigError.badValue(flag, raw, "on | off")
                }
            case "--timeout":
                let raw = try next(flag)
                guard let seconds = TimeInterval(raw) else {
                    throw FlowConfigError.badValue(flag, raw, "seconds")
                }
                config.timeout = seconds
            case "--help", "-h":
                throw FlowConfigError.helpRequested
            default:
                throw FlowConfigError.unknownFlag(flag)
            }
            index += 1
        }

        if asrOnly != nil || smartTurnOnly != nil {
            let asrs: [VoicePipelineFactory.ASRChoice] =
                asrOnly.map { [$0] } ?? [.englishOnlyFast, .multilingual]
            let turns: [Bool] = smartTurnOnly.map { [$0] } ?? [false, true]
            config.only = asrs.flatMap { asr in turns.map { FlowCombination(asr: asr, smartTurn: $0) } }
        }
        return config
    }

    func banner() -> String {
        var lines = ["Canvas flow check — the REAL VoicePipelineFactory chain, one fixture, every stage asserted"]
        lines.append("  fixture    \(fixture.path)")
        lines.append("  expects    \"\(expectedTranscript)\"")
        lines.append("  session    \(sessionID)")
        lines.append("  repo       \(repoPath)")
        lines.append("  TTS        \(ttsEngine == .pocket ? "PocketTTS (fallback permitted)" : "system voice")")
        lines.append("  smart turn " + (smartTurnModel?.path ?? "no model given — the two 'on' rows will be skipped"))
        lines.append("  matrix     \(combinations.map(\.label).joined(separator: " | "))")
        return lines.joined(separator: "\n")
    }

    static let usage = """
    swift run CanvasMac flow [options]

      --fixture <path.wav>   16 kHz mono WAV (default: Tests/Fixtures/tc1/03-short-fluent.wav)
      --expect "<text>"      what the fixture says (default: "what did the last turn do")
      --session <id>         session id for VoiceContext/FactStore (default: flow-check)
      --repo <path>          repository the credential and context are read from (default: cwd)
      --smart-turn <p.onnx>  smart-turn-v3.2-cpu.onnx. Without it the two "on"
                             rows of the matrix are SKIPPED, not silently passed.
                             huggingface.co/pipecat-ai/smart-turn-v3
      --tts system|pocket    which TTS engine (default: system). `pocket` is a flow
                             question only — a reported fallback to the system voice
                             is a PASS.
      --asr eou|parakeet     run only this ASR (default: both)
      --turn on|off          run only this Smart Turn setting (default: both)
      --timeout <seconds>    how long one combination may take (default: 90)

    Needs an LLM credential (CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY, from
    the repo's .env or the environment) — the chain does not complete without one,
    and this check fails clearly rather than reporting a partial pass.
    """
}
