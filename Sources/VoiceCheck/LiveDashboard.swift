import Base
import Perceive
import Foundation
import SmartTurnKit

// One actor so two lanes never interleave half-written lines; line-oriented so `| tee` output stays readable.

enum SmartTurnVerdict: Sendable {
    case endTurn
    /// `consecutive` counts holds in this silence run.
    case keepListening(consecutive: Int)
    case ceiling
    /// Too little audio to judge; falls through to the silence rule.
    case abstained
}

struct SmartTurnDecisionRecord: Sendable {
    let lane: LiveLaneModel
    let silenceMilliseconds: Int
    let score: Float?
    let verdict: SmartTurnVerdict
    let totalMilliseconds: Double?
}

struct LiveTurnRecord: Sendable {
    let lane: LiveLaneModel
    let index: Int
    var firstPartialMs: Int?
    var turnEndMs: Int?
    var ttftMs: Int?
    var endReason: String = "—"
    var chunks = 0
    var speechChunks = 0
    var maxInterimCharacters = 0
    var revisions = 0
    var confirmedText = ""
    var asrReturnedEmpty = false
    var failure: String?
    /// The verdict waits for this and `turnEndMs`: `ASRProcessor` pushes its answer before forwarding `UserStoppedSpeakingFrame`.
    var resultRecorded = false
}

actor LiveDashboard {
    private let config: LiveConfig
    private let startedAt = Date()
    private let color: Bool

    private struct LaneState {
        var turnIndex = 0
        /// When the VAD decided the turn opened, not when the frame reached the tail, so ASR warm-up is not folded into timings.
        var turnStartedAt: Date?
        var turnEndDecidedAt: Date?
        var silenceSeconds: TimeInterval = 0
        var lastTick: Date?
        var lastProbability: Float = 0
        var chunksThisTurn = 0
        var speechChunksThisTurn = 0
        var turnOpen: Bool { turnStartedAt != nil }
        var interim = ""
        var current: LiveTurnRecord?
        /// TTFT anchor: the transcript reaches the tail only after the LLM call, because `LLMProcessor` holds its node.
        var lastTurnEndDecidedAt: Date?
        var replyText = ""
        var bargeIn = BargeInGate()
        var bargeInReported = false
        var smartTurnScore: Float?
        /// Non-trivial energy the VAD called silence; catches a "yes" lost before a turn opens.
        var energeticButSilent = 0
    }

    private var lanes: [LiveLaneModel: LaneState] = [:]
    private var records: [LiveTurnRecord] = []
    private var smartTurnDecisions: [SmartTurnDecisionRecord] = []
    private var resumptions: [Int] = []

    init(config: LiveConfig, lanes laneModels: [LiveLaneModel]) {
        self.config = config
        self.color = config.color && isatty(fileno(stdout)) == 1
        for model in laneModels {
            var state = LaneState()
            state.bargeIn = BargeInGate(
                requiredRunChunks: config.bargeInRunChunks,
                minimumPartialCharacters: config.bargeInMinimumCharacters
            )
            lanes[model] = state
        }
    }

    // MARK: - Chunk-level VAD

    /// `VoiceActivityFrame` carries only 1.0/0.0, so the raw probability is reported here.
    func vadChunk(
        lane: LiveLaneModel, probability: Float, above: Bool, rms: Float, inferenceMs: Double
    ) {
        guard var state = lanes[lane] else { return }
        let now = Date()
        // Mirrors `VADProcessor`'s onset gate and silence clock, which it does not expose, to timestamp decisions; drift shows as lag.
        let elapsed = state.lastTick.map { now.timeIntervalSince($0) } ?? 0
        state.lastTick = now
        state.lastProbability = probability

        if state.turnStartedAt == nil, above {
            state.turnStartedAt = now
            state.turnEndDecidedAt = nil
            state.silenceSeconds = 0
            state.chunksThisTurn = 0
            state.speechChunksThisTurn = 0
        }
        if above {
            state.silenceSeconds = 0
        } else if state.turnOpen {
            state.silenceSeconds += elapsed
        }
        if !above, rms > 0.01 {
            state.energeticButSilent += 1
        }
        if state.turnOpen {
            state.chunksThisTurn += 1
            if above { state.speechChunksThisTurn += 1 }
            if state.turnEndDecidedAt == nil, state.silenceSeconds >= config.turnEndSeconds {
                state.turnEndDecidedAt = now
                state.lastTurnEndDecidedAt = now
            }
        }

        // Shadow barge-in gate: answers only whether a barge-in would have fired.
        let signal = state.bargeIn.admit(isAboveThreshold: above)
        if signal == .bargeIn, !state.bargeInReported {
            state.bargeInReported = true
            emit(lane, "barge-in", "shadow gate WOULD have cut a reply off here"
                + " (run \(config.bargeInRunChunks) chunks of speech)")
        }

        lanes[lane] = state

        guard config.verboseVAD || state.turnOpen else { return }
        let verdict = above ? paint("SPEECH ", .green) : paint("silence", .dim)
        var line = String(
            format: "p=%.3f %@  rms=%.4f  vad=%4.1fms", probability, verdict as NSString, rms, inferenceMs)
        if state.turnOpen {
            let clock = Int((state.silenceSeconds * 1000).rounded())
            // VADProcessor's clock, which resets while Smart Turn holds a turn; real silence is on the SMART-TURN line.
            let bar = clock >= config.turnEndMilliseconds
                ? paint("\(clock)/\(config.turnEndMilliseconds)ms", .yellow)
                : "\(clock)/\(config.turnEndMilliseconds)ms"
            let turnAge = state.turnStartedAt.map { Date().timeIntervalSince($0) } ?? 0
            line += String(format: "  silence %@  turn OPEN %.2fs", bar as NSString, turnAge)
            if let score = state.smartTurnScore {
                line += String(format: "  smart-turn %.2f", score)
            }
        } else {
            line += "  turn closed"
        }
        emit(lane, "vad", line)
    }

    func smartTurnDecision(
        lane: LiveLaneModel, silence: TimeInterval, score: Float?,
        timing: SmartTurnTiming?, verdict: SmartTurnVerdict
    ) {
        guard var state = lanes[lane] else { return }
        state.smartTurnScore = score
        lanes[lane] = state

        let milliseconds = Int((silence * 1000).rounded())
        let baseline = config.silenceMilliseconds
        let scoreText = score.map { String(format: "smartturn %.2f", $0) } ?? "smartturn —"

        let comparison: String
        switch verdict {
        case .endTurn:
            comparison = milliseconds >= baseline
                ? "vs \(baseline)ms fixed: would also have ended, \(milliseconds - baseline)ms ago"
                : "vs \(baseline)ms fixed: would wait \(baseline - milliseconds)ms more"
        case .keepListening:
            comparison = milliseconds >= baseline
                ? paint("vs \(baseline)ms fixed: WOULD HAVE CUT THE SPEAKER OFF"
                    + " \(milliseconds - baseline)ms ago", .red)
                : "vs \(baseline)ms fixed: would cut in \(baseline - milliseconds)ms"
        case .ceiling:
            comparison = "vs \(baseline)ms fixed: would have ended \(milliseconds - baseline)ms ago"
        case .abstained:
            comparison = "vs \(baseline)ms fixed: would wait \(max(0, baseline - milliseconds))ms more"
        }

        let decision: String
        switch verdict {
        case .endTurn:
            decision = paint("complete → END TURN", .green)
        case let .keepListening(consecutive):
            decision = paint("incomplete → keep listening", .yellow)
                + (consecutive > 1 ? " (held \(consecutive)×)" : "")
        case .ceiling:
            decision = paint("ceiling \(config.smartTurnMaximumMilliseconds)ms → END TURN", .yellow)
        case .abstained:
            decision = "abstained → falls through to the silence rule"
        }

        var line = "silence \(milliseconds)ms · \(scoreText) \(decision)"
        line += "      (\(comparison))"
        if let timing {
            line += String(
                format: "  [mel %.1fms + onnx %.1fms]",
                timing.melMilliseconds, timing.inferenceMilliseconds)
        }
        emit(lane, "SMART-TURN", line)
        smartTurnDecisions.append(
            SmartTurnDecisionRecord(
                lane: lane, silenceMilliseconds: milliseconds, score: score,
                verdict: verdict, totalMilliseconds: timing?.totalMilliseconds))
    }

    func smartTurnResumed(lane: LiveLaneModel, heldSilence: TimeInterval) {
        let milliseconds = Int((heldSilence * 1000).rounded())
        resumptions.append(milliseconds)
        var line = "speaker RESUMED after \(milliseconds)ms of silence — one turn, not two"
        if milliseconds >= config.silenceMilliseconds {
            line += "      (" + paint(
                "vs \(config.silenceMilliseconds)ms fixed: the sentence WOULD HAVE BEEN CUT IN HALF"
                    + " \(milliseconds - config.silenceMilliseconds)ms ago", .red) + ")"
        } else {
            line += "      (vs \(config.silenceMilliseconds)ms fixed: survived, with"
                + " \(config.silenceMilliseconds - milliseconds)ms to spare)"
        }
        emit(lane, "SMART-TURN", line)
    }

    // MARK: - Frames

    func observe(_ frame: any Frame, lane: LiveLaneModel) {
        guard var state = lanes[lane] else { return }
        let now = Date()

        switch frame {
        case is UserStartedSpeakingFrame:
            state.turnIndex += 1
            state.interim = ""
            state.smartTurnScore = nil
            // Flush a record whose turn ended without both halves.
            if state.current != nil {
                lanes[lane] = state
                finishTurn(lane: lane, force: true)
                state = lanes[lane] ?? state
            }
            state.current = LiveTurnRecord(lane: lane, index: state.turnIndex)
            lanes[lane] = state
            let lag = state.turnStartedAt.map { Int(now.timeIntervalSince($0) * 1000) } ?? 0
            emit(lane, "TURN", paint("▶ turn \(state.turnIndex) OPEN — VAD onset gate admitted speech", .green)
                + "  (frame reached the tail \(lag) ms later; every timing below is measured from the"
                + " VAD's decision, not from this line)")

        case let interim as InterimTranscriptionFrame:
            let text = interim.text
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { lanes[lane] = state; return }
            // Decoded words fire the gate at `--bargein-chars` regardless of the VAD run.
            if state.bargeIn.admit(partial: text) == .bargeIn, !state.bargeInReported {
                state.bargeInReported = true
                emit(lane, "barge-in", "shadow gate WOULD have fired on the partial"
                    + " \"\(trimmed)\" (\(trimmed.count) chars ≥ \(config.bargeInMinimumCharacters))")
            }
            if state.current?.firstPartialMs == nil, let start = state.turnStartedAt {
                let ms = Int(now.timeIntervalSince(start) * 1000)
                state.current?.firstPartialMs = ms
                emit(lane, "TIMING", paint("first partial at \(ms) ms from turn open", .cyan))
            }
            let seenSoFar = state.current?.maxInterimCharacters ?? 0
            state.current?.maxInterimCharacters = max(seenSoFar, trimmed.count)
            if text == state.interim {
                lanes[lane] = state
                return
            }
            if text.hasPrefix(state.interim) {
                let added = String(text.dropFirst(state.interim.count))
                emit(lane, "asr", "\"\(text)\"   +\(paint(quoteVisible(added), .green))")
            } else {
                state.current?.revisions += 1
                let shared = commonPrefix(state.interim, text)
                emit(lane, "asr", paint("REVISED", .magenta)
                    + "  kept \"\(shared)\"  was \"\(state.interim)\"  now \"\(text)\"")
            }
            state.interim = text
            lanes[lane] = state

        case let stopped as UserStoppedSpeakingFrame:
            guard let start = state.turnStartedAt else { lanes[lane] = state; return }
            let decidedAt = state.turnEndDecidedAt ?? now
            let ms = Int(decidedAt.timeIntervalSince(start) * 1000)
            state.current?.turnEndMs = ms
            state.current?.endReason = "\(stopped.reason)"
            state.current?.chunks = state.chunksThisTurn
            state.current?.speechChunks = state.speechChunksThisTurn
            let reason = stopped.reason == .silence
                ? "\(config.turnEndMilliseconds) ms of silence"
                    + (config.smartTurnModel == nil ? "" : ", released by Smart Turn")
                : "the 30 s cap"
            emit(lane, "TIMING", paint("turn end at \(ms) ms — \(reason)", .cyan))
            let pendingResult = state.current?.resultRecorded ?? false
            // Re-arm immediately, as `VADProcessor.rearmForNextTurn` does.
            state.turnStartedAt = nil
            state.turnEndDecidedAt = nil
            state.silenceSeconds = 0
            state.chunksThisTurn = 0
            state.speechChunksThisTurn = 0
            lanes[lane] = state
            if pendingResult { finishTurn(lane: lane) }

        case let transcription as TranscriptionFrame:
            state.current?.confirmedText = transcription.text
            state.current?.resultRecorded = true
            emit(lane, "TRANSCRIPT", paint("\"\(transcription.text)\"", .bold))
            lanes[lane] = state
            finishTurn(lane: lane)

        case is LLMResponseStartFrame:
            state.replyText = ""
            lanes[lane] = state
            emit(lane, "LLM", "request sent, stream open — waiting for the first token")

        case let end as LLMResponseEndFrame:
            let reply = state.replyText
            lanes[lane] = state
            emit(lane, "LLM", "response end (stopReason: \(end.stopReason ?? "none")), "
                + (reply.isEmpty ? "NO TEXT DELTAS AT ALL" : "\(reply.count) chars: \"\(reply)\""))

        case let tool as ToolCallFrame:
            lanes[lane] = state
            emit(lane, "LLM", "tool call \(tool.name) \(tool.input)")

        case let tts as TTSTextFrame:
            lanes[lane] = state
            emit(lane, "reply", "\(tts.chunk)")

        case let text as LLMTextFrame:
            if state.current?.ttftMs == nil {
                let from = state.lastTurnEndDecidedAt ?? now
                let ms = Int(now.timeIntervalSince(from) * 1000)
                state.current?.ttftMs = ms
                emit(lane, "TIMING", paint(
                    "TTFT \(ms) ms — first LLM token, measured from the turn-end decision", .cyan))
            }
            state.replyText += text.delta
            lanes[lane] = state

        case let outcome as OutcomeFrame:
            switch outcome.outcome {
            case .idle:
                state.current?.asrReturnedEmpty = true
                state.current?.resultRecorded = true
                lanes[lane] = state
                finishTurn(lane: lane)
            case let .failed(reason):
                state.current?.failure = reason
                state.current?.resultRecorded = true
                lanes[lane] = state
                emit(lane, "FAIL", paint(reason, .red))
                finishTurn(lane: lane)
            default:
                lanes[lane] = state
            }

        case let state_ as StateFrame:
            emit(lane, "state", "\(state_.state)")
            lanes[lane] = state

        case let error as ErrorFrame:
            emit(lane, "ERROR", paint(error.message + (error.fatal ? " (fatal)" : ""), .red))
            lanes[lane] = state

        default:
            lanes[lane] = state
            if ProcessInfo.processInfo.environment["VOICECHECK_FRAME_TRACE"] == "1" {
                emit(lane, "frame", "\(type(of: frame))")
            }
        }
    }

    func interrupted(lane: LiveLaneModel) {
        emit(lane, "state", "interrupted — per-turn state discarded")
    }

    private func finishTurn(lane: LiveLaneModel, force: Bool = false) {
        guard var state = lanes[lane], let record = state.current else { return }
        guard force || (record.resultRecorded && record.turnEndMs != nil) else { return }
        let spoken = record.confirmedText.trimmingCharacters(in: .whitespacesAndNewlines)

        if record.failure != nil {
        } else if spoken.isEmpty {
            let audioMs = record.chunks * config.chunkMilliseconds
            var diagnosis = paint("LOST — nothing was transcribed.", .red) + "\n"
            diagnosis += "             VAD:  opened a turn (so audio DID cross the threshold),"
                + " \(record.speechChunks)/\(record.chunks) chunks above it, ~\(audioMs) ms of audio\n"
            diagnosis += "             ASR:  received that audio and returned "
            if record.maxInterimCharacters > 0 {
                diagnosis += "partials up to \(record.maxInterimCharacters) chars,"
                    + " then confirmed EMPTY — the model dropped what it had at the boundary"
            } else {
                diagnosis += "no partial at any point and an empty confirmation"
                    + " — the model never decoded a token from this audio"
            }
            if record.turnEndMs != nil, record.firstPartialMs == nil {
                diagnosis += "\n             so: the turn was too short for this model's window to emit anything"
                    + " before the boundary arrived. Try --silence-ms higher, or the other --model."
            }
            emit(lane, "VERDICT", diagnosis)
        } else {
            emit(lane, "VERDICT", paint("heard: \"\(spoken)\"", .green)
                + "  (\(record.revisions) revision\(record.revisions == 1 ? "" : "s"))")
        }

        records.append(record)
        state.current = nil
        state.interim = ""
        state.bargeIn = BargeInGate(
            requiredRunChunks: config.bargeInRunChunks,
            minimumPartialCharacters: config.bargeInMinimumCharacters
        )
        state.bargeInReported = false
        lanes[lane] = state
    }

    // MARK: - Summary

    func summary() {
        for lane in lanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
            finishTurn(lane: lane, force: true)
        }
        print("")
        print("── summary ─────────────────────────────────────────────────────────────────────")
        print("lane      turn  firstPartial   turnEnd      TTFT  revisions  end       text")
        for record in records {
            let first = record.firstPartialMs.map { "\($0) ms" } ?? "never"
            let end = record.turnEndMs.map { "\($0) ms" } ?? "—"
            let ttft = record.ttftMs.map { "\($0) ms" } ?? "—"
            let text = record.failure
                ?? (record.confirmedText.isEmpty ? "<EMPTY — see VERDICT above>" : record.confirmedText)
            print([
                record.lane.label,
                pad("\(record.index)", 5, right: true),
                pad(first, 13, right: true),
                pad(end, 9, right: true),
                pad(ttft, 9, right: true),
                pad("\(record.revisions)", 10, right: true),
                pad(record.endReason, 9),
                text,
            ].joined(separator: " "))
        }
        if records.isEmpty {
            print("(no turn ever opened — the VAD never admitted speech)")
        }
        for (model, state) in lanes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
            if state.energeticButSilent > 0 {
                print("\(model.label)  \(state.energeticButSilent) chunk(s) carried real energy"
                    + " (rms > 0.01) while the VAD called them silence"
                    + " — lower --vad-threshold to see whether a short word is dying here.")
            }
        }
        if !smartTurnDecisions.isEmpty {
            print("")
            print("── smart turn ──────────────────────────────────────────────────────────────────")
            var ended = 0
            var held = 0
            var ceilings = 0
            var abstained = 0
            var savedMilliseconds = 0
            var cutsAvoided = 0
            for decision in smartTurnDecisions {
                switch decision.verdict {
                case .endTurn:
                    ended += 1
                    savedMilliseconds += config.silenceMilliseconds - decision.silenceMilliseconds
                case .keepListening:
                    held += 1
                    if decision.silenceMilliseconds >= config.silenceMilliseconds { cutsAvoided += 1 }
                case .ceiling: ceilings += 1
                case .abstained: abstained += 1
                }
            }
            let latencies = smartTurnDecisions.compactMap(\.totalMilliseconds)
            print("\(smartTurnDecisions.count) decision(s): \(ended) ended the turn, \(held) held it open,"
                + " \(ceilings) hit the \(config.smartTurnMaximumMilliseconds) ms ceiling,"
                + " \(abstained) abstained")
            if ended > 0 {
                // Signed: a hesitation held through ends later than the flat threshold.
                let verb = savedMilliseconds >= 0 ? "removed" : "ADDED"
                print("against the \(config.silenceMilliseconds) ms flat threshold:"
                    + " \(abs(savedMilliseconds)) ms of dead air \(verb) across \(ended) turn end(s)"
                    + " (mean \(abs(savedMilliseconds) / ended) ms each)")
            }
            let rescued = resumptions.filter { $0 >= config.silenceMilliseconds }
            print("\(resumptions.count) pause(s) were held and then RESUMED by the speaker"
                + (resumptions.isEmpty ? "" : " — silence reached \(resumptions.map(String.init).joined(separator: ", ")) ms"))
            print("of those, \(rescued.count) ran past \(config.silenceMilliseconds) ms:"
                + " \(rescued.count) sentence(s) the flat threshold would have cut in half"
                + " and this one kept whole")
            if cutsAvoided > 0 {
                print("(\(cutsAvoided) individual decision(s) were also taken past the flat threshold)")
            }
            if !latencies.isEmpty {
                let mean = latencies.reduce(0, +) / Double(latencies.count)
                print(String(
                    format: "detector cost: mean %.1f ms per decision (mel + ONNX, CPU), max %.1f ms",
                    mean, latencies.max() ?? 0))
            }
        }

        let lanesWithTurns = Set(records.map(\.lane.rawValue))
        if lanesWithTurns.count > 1 {
            print("")
            for model in lanes.keys.sorted(by: { $0.rawValue < $1.rawValue }) {
                let mine = records.filter { $0.lane == model }
                let firsts = mine.compactMap(\.firstPartialMs)
                let mean = firsts.isEmpty ? 0 : firsts.reduce(0, +) / firsts.count
                print("\(model.label)  mean first partial \(mean) ms"
                    + "  (\(firsts.count)/\(mine.count) turns produced one)")
            }
        }
    }

    // MARK: - Printing

    /// Counts characters: `%@` mis-measures the em dash.
    private func pad(_ text: String, _ width: Int, right: Bool = false) -> String {
        let padding = String(repeating: " ", count: max(0, width - text.count))
        return right ? padding + text : text + padding
    }

    private func emit(_ lane: LiveLaneModel, _ kind: String, _ message: String) {
        let stamp = String(format: "[%7.3fs]", Date().timeIntervalSince(startedAt))
        print("\(stamp) \(lane.label) \(kind.padding(toLength: 11, withPad: " ", startingAt: 0)) \(message)")
        fflush(stdout)
    }

    func note(_ message: String) {
        let stamp = String(format: "[%7.3fs]", Date().timeIntervalSince(startedAt))
        print("\(stamp) \(message)")
        fflush(stdout)
    }

    private enum Colour: String {
        case green = "32", red = "31", yellow = "33", cyan = "36", magenta = "35", dim = "2", bold = "1"
    }

    private func paint(_ text: String, _ colour: Colour) -> String {
        guard color else { return text }
        return "\u{1B}[\(colour.rawValue)m\(text)\u{1B}[0m"
    }

    /// Shows whitespace-only appends; an ASR emitting " " differs from one emitting nothing.
    private func quoteVisible(_ text: String) -> String {
        text.isEmpty ? "\"\"" : "\"\(text.replacingOccurrences(of: " ", with: "␣"))\""
    }

    private func commonPrefix(_ a: String, _ b: String) -> String {
        String(zip(a, b).prefix { $0.0 == $0.1 }.map(\.0))
    }
}
