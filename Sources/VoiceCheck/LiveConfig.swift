import Runtime
import Perceive
import FluidAudio
import Foundation

// `banner()` prints every knob, so a run is reproducible from its first lines; read nothing else at runtime.

enum LiveModelChoice: String, Sendable {
    case eou
    case parakeet
    case both

    var lanes: [LiveLaneModel] {
        switch self {
        case .eou: return [.eou]
        case .parakeet: return [.parakeet]
        case .both: return [.eou, .parakeet]
        }
    }
}

enum LiveLaneModel: String, Sendable {
    case eou
    case parakeet

    var label: String {
        switch self {
        case .eou: return "EOU     "
        case .parakeet: return "PARAKEET"
        }
    }
}

enum LiveSource: Sendable {
    case microphone
    case file(URL)
}

struct LiveConfig: Sendable {
    var source: LiveSource = .microphone
    var model: LiveModelChoice = .eou

    // MARK: Audio

    /// 256 ms is `VadManager.chunkSize`; shorter chunks are padded, longer ones silently truncated.
    var chunkMilliseconds: Int = 256

    /// Lets the silence clock end the last turn after `--file` runs out.
    var tailSilenceMilliseconds: Int = 2_000

    // MARK: Turn detection

    var silenceMilliseconds: Int = 900

    var vadThreshold: Float = 0.85

    // MARK: Barge-in (shadow gate — see LiveDashboard)

    var bargeInRunChunks: Int = BargeInGate.measuredRequiredRunChunks
    var bargeInMinimumCharacters: Int = BargeInGate.measuredMinimumPartialCharacters

    // MARK: ASR windows

    var eouDebounceMilliseconds: Int = 1_280
    /// FluidAudio offers 160 and 320; anything below 240 rounds to 160.
    var eouChunkMilliseconds: Int = 160

    /// Held equal to `ParakeetStreamingASR.turnSized` so numbers describe the shipping app; change both together.
    var parakeetChunkSeconds: Double = 2.0
    var parakeetHypothesisSeconds: Double = 0.5
    var parakeetLeftContextSeconds: Double = 1.0
    var parakeetRightContextSeconds: Double = 0.5
    var parakeetMinContextSeconds: Double = 0.5
    var parakeetConfirmationThreshold: Double = 0.0

    // MARK: Smart Turn

    /// `nil` (the default) keeps one flat silence threshold and loads no model.
    var smartTurnModel: URL?

    /// Silence at which the VAD asks Smart Turn; a wrong guess costs one 35 ms model call.
    var smartTurnCandidateMilliseconds: Int = 200

    /// Hard ceiling: the turn ends regardless of the model, so a misprediction cannot hang the conversation.
    var smartTurnMaximumMilliseconds: Int = 2_500

    var smartTurnThreshold: Float = 0.5

    var turnEndMilliseconds: Int {
        smartTurnModel == nil ? silenceMilliseconds : smartTurnCandidateMilliseconds
    }

    var turnEndSeconds: TimeInterval { Double(turnEndMilliseconds) / 1_000 }
    var smartTurnMaximumSeconds: TimeInterval { Double(smartTurnMaximumMilliseconds) / 1_000 }

    // MARK: LLM

    var llmSessionID: String?

    // MARK: Display

    var verboseVAD: Bool = true
    var color: Bool = true

    var chunkSamples: Int { max(1, Int(16_000.0 * Double(chunkMilliseconds) / 1000.0)) }
    var chunkDuration: TimeInterval { Double(chunkMilliseconds) / 1000.0 }
    var silenceSeconds: TimeInterval { Double(silenceMilliseconds) / 1000.0 }

    var slidingWindowConfig: SlidingWindowAsrConfig {
        SlidingWindowAsrConfig(
            chunkSeconds: parakeetChunkSeconds,
            hypothesisChunkSeconds: parakeetHypothesisSeconds,
            leftContextSeconds: parakeetLeftContextSeconds,
            rightContextSeconds: parakeetRightContextSeconds,
            minContextForConfirmation: parakeetMinContextSeconds,
            confirmationThreshold: parakeetConfirmationThreshold
        )
    }

    var eouChunkSize: StreamingChunkSize {
        eouChunkMilliseconds < 240 ? .ms160 : .ms320
    }

    static func parse(_ args: [String]) throws -> LiveConfig {
        var config = LiveConfig()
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
            case "--model":
                let raw = try next(flag)
                guard let choice = LiveModelChoice(rawValue: raw) else {
                    throw LiveError.badValue(flag, raw, "eou | parakeet | both")
                }
                config.model = choice
            case "--chunk-ms":
                config.chunkMilliseconds = try intValue(flag, try next(flag))
            case "--tail-ms":
                config.tailSilenceMilliseconds = try intValue(flag, try next(flag))
            case "--silence-ms":
                config.silenceMilliseconds = try intValue(flag, try next(flag))
            case "--vad-threshold":
                config.vadThreshold = Float(try doubleValue(flag, try next(flag)))
            case "--bargein-run":
                config.bargeInRunChunks = try intValue(flag, try next(flag))
            case "--bargein-chars":
                config.bargeInMinimumCharacters = try intValue(flag, try next(flag))
            case "--eou-debounce-ms":
                config.eouDebounceMilliseconds = try intValue(flag, try next(flag))
            case "--eou-chunk-ms":
                config.eouChunkMilliseconds = try intValue(flag, try next(flag))
            case "--pk-chunk-s":
                config.parakeetChunkSeconds = try doubleValue(flag, try next(flag))
            case "--pk-hypothesis-s":
                config.parakeetHypothesisSeconds = try doubleValue(flag, try next(flag))
            case "--pk-left-s":
                config.parakeetLeftContextSeconds = try doubleValue(flag, try next(flag))
            case "--pk-right-s":
                config.parakeetRightContextSeconds = try doubleValue(flag, try next(flag))
            case "--pk-min-context-s":
                config.parakeetMinContextSeconds = try doubleValue(flag, try next(flag))
            case "--pk-confirm":
                config.parakeetConfirmationThreshold = try doubleValue(flag, try next(flag))
            case "--smart-turn":
                config.smartTurnModel = URL(fileURLWithPath: try next(flag))
            case "--st-candidate-ms":
                config.smartTurnCandidateMilliseconds = try intValue(flag, try next(flag))
            case "--st-max-ms":
                config.smartTurnMaximumMilliseconds = try intValue(flag, try next(flag))
            case "--st-threshold":
                config.smartTurnThreshold = Float(try doubleValue(flag, try next(flag)))
            case "--llm":
                config.llmSessionID = try next(flag)
            case "--quiet-vad":
                config.verboseVAD = false
            case "--no-color":
                config.color = false
            case "--help", "-h":
                throw LiveError.helpRequested
            default:
                throw LiveError.unknownFlag(flag)
            }
            index += 1
        }
        return config
    }

    private static func intValue(_ flag: String, _ raw: String) throws -> Int {
        guard let value = Int(raw) else { throw LiveError.badValue(flag, raw, "an integer") }
        return value
    }

    private static func doubleValue(_ flag: String, _ raw: String) throws -> Double {
        guard let value = Double(raw) else { throw LiveError.badValue(flag, raw, "a number") }
        return value
    }

    func banner() -> String {
        var lines: [String] = []
        lines.append("VoiceCheck live — the real Pipeline, the real processors, one lane per ASR model")
        switch source {
        case .microphone:
            lines.append("  input             microphone, continuous, AEC on (ctrl-C to stop)")
        case let .file(url):
            lines.append("  input             \(url.path) — fed in \(chunkMilliseconds) ms chunks at wall-clock speed")
        }
        lines.append("  models            \(model.rawValue)")
        lines.append("  chunk             \(chunkMilliseconds) ms (\(chunkSamples) samples @ 16 kHz)")
        if smartTurnModel == nil {
            lines.append("  silence threshold \(silenceMilliseconds) ms  (TurnDetectionTuning.candidateSilence)")
        } else {
            lines.append("  silence threshold \(smartTurnCandidateMilliseconds) ms candidate →"
                + " Smart Turn decides → \(smartTurnMaximumMilliseconds) ms ceiling"
                + "   (TurnDetectionTuning.candidateSilence / .maximumSilence)")
            lines.append("  BASELINE          \(silenceMilliseconds) ms flat — not used to end a turn in this"
                + " run, printed beside every decision so the two can be compared")
        }
        lines.append("  VAD threshold     \(String(format: "%.2f", vadThreshold))  (VadConfig.defaultThreshold)")
        lines.append("  onset run         1 chunk — FIXED. VADProcessor hard-codes"
            + " SpeechOnsetGate.measuredRequiredRunChunks and exposes no seam; not tunable from here.")
        lines.append("  barge-in gate     run \(bargeInRunChunks) chunks, min \(bargeInMinimumCharacters)"
            + " partial chars — SHADOW ONLY (no TTS in this tool; shows when barge-in WOULD have fired)")
        if model.lanes.contains(.eou) {
            lines.append("  EOU               chunk \(eouChunkSize) (asked \(eouChunkMilliseconds) ms),"
                + " eouDebounceMs \(eouDebounceMilliseconds)")
        }
        if model.lanes.contains(.parakeet) {
            lines.append(String(
                format: "  Parakeet          chunk %.1fs, hypothesis %.1fs, left %.1fs, right %.1fs,"
                    + " minContext %.1fs, confirm %.2f",
                parakeetChunkSeconds, parakeetHypothesisSeconds, parakeetLeftContextSeconds,
                parakeetRightContextSeconds, parakeetMinContextSeconds, parakeetConfirmationThreshold))
        }
        if case .file = source {
            lines.append("  tail silence      \(tailSilenceMilliseconds) ms appended so the last turn can end")
        }
        lines.append("  smart turn        " + (smartTurnModel.map {
            "\($0.path)  threshold \(String(format: "%.2f", smartTurnThreshold)),"
                + " ONNX Runtime CPU EP (CoreML EP deliberately NOT registered)"
        } ?? "not enabled (--smart-turn <model.onnx>) — flat threshold only"))
        lines.append("  LLM / TTFT        " + (llmSessionID.map { "on, session \($0)" } ?? "off (--llm <sessionID>)"))
        return lines.joined(separator: "\n")
    }

    static let usage = """
    swift run VoiceCheck live [options]

      --mic                     continuous microphone capture with AEC (default)
      --file <path.wav>         a 16 kHz mono WAV, fed in chunks at wall-clock speed
      --model eou|parakeet|both which streaming ASR to run; `both` runs two independent
                                pipelines over the same audio, side by side

      --chunk-ms <n>            audio chunk size (default 256 — the Silero window)
      --tail-ms <n>             silence appended after a file ends (default 2000)
      --silence-ms <n>          turn-end silence threshold (default 900)
      --vad-threshold <f>       Silero probability threshold (default 0.85)

      --bargein-run <n>         shadow barge-in gate run length (default 3)
      --bargein-chars <n>       shadow barge-in minimum partial characters (default 2)

      --eou-chunk-ms <n>        EOU streaming chunk: 160 | 320 (default 160)
      --eou-debounce-ms <n>     StreamingEouAsrManager.eouDebounceMs (default 1280)

      --pk-chunk-s <f>          Parakeet sliding window chunk seconds (default 3.0)
      --pk-hypothesis-s <f>     hypothesis chunk seconds (default 0.5)
      --pk-left-s <f>           left context seconds (default 1.0)
      --pk-right-s <f>          right context seconds (default 1.0)
      --pk-min-context-s <f>    minimum context before confirmation (default 2.0)
      --pk-confirm <f>          confirmation threshold (default 0.85)

      --smart-turn <path.onnx>  semantic endpointing: at --st-candidate-ms of silence, ask
                                Smart Turn v3 whether the sentence is finished, and end the
                                turn now or keep listening. OFF by default. Each decision
                                prints what the flat --silence-ms threshold would have done.
                                Model: huggingface.co/pipecat-ai/smart-turn-v3
                                → smart-turn-v3.2-cpu.onnx (8.3 MB, BSD-2-Clause)
      --st-candidate-ms <n>     silence at which Smart Turn is asked (default 200)
      --st-max-ms <n>           ceiling — turn ends regardless of the model (default 2500)
      --st-threshold <f>        P(complete) at or above which the turn ends (default 0.50)

      --llm <sessionID>         make the real model call so TTFT can be measured
      --quiet-vad               print chunk lines only inside an open turn
      --no-color                plain output (also the default when stdout is not a terminal)
    """
}

enum LiveError: Error, CustomStringConvertible {
    case missingValue(String)
    case badValue(String, String, String)
    case unknownFlag(String)
    case helpRequested
    case fileNotFound(URL)
    case noCredential

    var description: String {
        switch self {
        case let .missingValue(flag): return "\(flag) needs a value"
        case let .badValue(flag, raw, expected): return "\(flag): \"\(raw)\" is not \(expected)"
        case let .unknownFlag(flag): return "unknown option \(flag)"
        case .helpRequested: return LiveConfig.usage
        case let .fileNotFound(url): return "no such file: \(url.path)"
        case .noCredential:
            return "--llm needs a credential; add CLAUDE_CODE_OAUTH_TOKEN to .env"
        }
    }
}
