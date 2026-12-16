import Foundation
import Base
import RuntimeCore
import PerceiveCore
import Stage
import AssemblyCore
import JournalKit
import KnowledgeBase

/// A `scripts/replay-perception` case: a logged window's outside inputs and model calls.
public struct PerceptionCase: @unchecked Sendable {
    public struct Input: Sendable, Equatable {
        public var kind: String
        public var t: Double
        public var text: String?
        public var silence: Double?
    }

    public struct Call: @unchecked Sendable {
        public var part: String
        public var words: String
        public var started: Double
        public var firstOutput: Double?
        public var done: Double
        public var outcome: String
        /// Jev's recorded `jev` object, or `{"chunks": [...]}` for `voice_reply`; `nil` when the log has none.
        public var answer: [String: Any]?
    }

    public var name: String
    public var end: Double
    public var inputs: [Input]
    public var calls: [Call]
    /// Milliseconds after `started`, per part and field (`first_output`, `done`).
    public var delays: [String: [String: Double]]
    public var jitter: (seed: UInt64, spreadMilliseconds: Double)?
    public var knownIssues: [String]

    public init(contentsOf url: URL) throws {
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
        name = url.deletingPathExtension().lastPathComponent
        // Stable: inputs at the same time keep the case's order.
        inputs = (object["inputs"] as? [[String: Any]] ?? []).enumerated().sorted {
            (Self.number($0.element["t"]) ?? 0, $0.offset) < (Self.number($1.element["t"]) ?? 0, $1.offset)
        }.map(\.element).map {
            Input(kind: $0["kind"] as? String ?? "", t: Self.number($0["t"]) ?? 0,
                  text: $0["text"] as? String, silence: Self.number($0["silence"]))
        }
        calls = (object["calls"] as? [[String: Any]] ?? []).map {
            Call(part: $0["part"] as? String ?? "", words: $0["words"] as? String ?? "",
                 started: Self.number($0["started"]) ?? 0, firstOutput: Self.number($0["first_output"]),
                 done: Self.number($0["done"]) ?? 0, outcome: $0["outcome"] as? String ?? "ok",
                 answer: $0["answer"] as? [String: Any])
        }
        end = Self.number(object["end"]) ?? ((inputs.map(\.t).max() ?? 0) + 1)
        delays = (object["delays"] as? [String: [String: Any]] ?? [:]).mapValues { $0.compactMapValues(Self.number) }
        if let jitter = object["jitter"] as? [String: Any] {
            self.jitter = (UInt64(Self.number(jitter["seed"]) ?? 1), Self.number(jitter["spread_ms"]) ?? 0)
        }
        knownIssues = ((object["expect"] as? [String: Any])?["known_issues"] as? [Any] ?? []).compactMap {
            ($0 as? String) ?? ($0 as? [String: Any])?["rule"] as? String
        }
    }

    private static func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
}

/// What the person saw right after one input, or one chunk: the caption and the chat pane's rows.
public struct PerceptionSnapshot: Sendable, Equatable, CustomStringConvertible {
    public var t: Double
    /// `nil` for a chunk with no input.
    public var input: PerceptionCase.Input?
    public var state: String
    public var partialTranscript: String
    public var replyPlaying: Bool
    public var chat: [String]

    public var description: String {
        String(format: "t=%.3f ", t) + "\(input.map(PerceptionReplay.describe) ?? "chunk") → caption \(state) partial=\"\(partialTranscript)\""
            + (replyPlaying ? " reply_playing" : "") + " chat=\(chat)"
    }
}

public struct PerceptionReplayResult: Sendable {
    public var snapshots: [PerceptionSnapshot]
    public var missingAnswers: [String]
    /// Every reply text the voice stand-in streamed.
    public var replyText: String
}

/// Plays a case through the chain `TurnChainBuilder` ships, on a replay clock, with recorded model answers.
public enum PerceptionReplay {
    /// One microphone chunk, as the Mac's capture sends.
    public static let frameSeconds = 0.16
    /// Real time given to the chain after each chunk.
    static let settle: Duration = .milliseconds(20)

    /// `scale` multiplies every model delay; `jitter` overrides the case's.
    public static func play(_ replay: PerceptionCase, scale: Double = 1,
                            jitter: (seed: UInt64, spreadMilliseconds: Double)? = nil) async throws
        -> PerceptionReplayResult {
        let clock = ReplayClock()
        let answers = RecordedCalls(replay, scale: scale, jitter: jitter ?? replay.jitter, clock: clock)
        let inputs = jittered(replay.inputs, jitter ?? replay.jitter)
        let transcriber = ScriptedTranscriber(awaitsFinals: true)

        let journal = try Journal.inMemory()
        let scope = ConversationScope.board(id: UUID(), sessionID: "replay")
        let history = ConversationResume.read(ledger: journal, scope: scope).history(ledger: journal, scope: scope)
        let queue = SpeechQueue(player: SilentUtterancePlayer())
        // What the speakers did, from the log; the chain's own queue stays idle, as it did in the log.
        let replyAudio = intervals(inputs, from: "reply_audio_start", to: "reply_audio_stop")
        let context: @Sendable () -> VoiceContext.Assembled = {
            VoiceContext.Assembled(prompt: "", cacheablePrefixLength: 0, hasFacts: false)
        }
        var voiceTurn = TurnChainBuilder.VoiceTurn(
            sender: ReplaySender(calls: answers), credential: VoiceCredential(kind: .anthropicAPIKey, token: "t"),
            model: "replay", context: context, router: ReplayRouter(calls: answers), presenter: nil)
        voiceTurn.speculativeJev = true
        voiceTurn.speculativeContext = context
        voiceTurn.priorHistory = { await history.messagesBeforePendingTurn }
        let vad = VADProcessor(classifier: ScriptedVoice(speech: intervals(inputs, from: "speech_start", to: "speech_stop"), clock: clock),
                               clock: { clock.now })
        let built = await TurnChainBuilder.build(
            typed: false, history: history, scope: scope, ledger: journal, voiceTurn: voiceTurn,
            speech: TurnChainBuilder.Speech(queue: queue),
            audio: TurnChainBuilder.Audio(capture: [("vad", vad)], transcriber: transcriber),
            trace: { _ in })
        await built.interruption?.setPendingTranscript { history.pendingSpokenTranscriptNow }

        let pipeline = await Pipeline(processors: built.processors)
        let caption = CaptionBox()
        let states = Task { for await state in pipeline.states { caption.apply(state) } }
        await pipeline.start()

        // −20 dBFS: above the frozen-partial backstop's quiet level.
        let chunk = CapturedAudio(samples: [Float](repeating: 0.1, count: Int(16_000 * frameSeconds)),
                                  sampleRate: 16_000)
        var snapshots: [PerceptionSnapshot] = []
        var next = 0
        var t = 0.0
        while t <= replay.end {
            clock.set(t)
            var applied: [PerceptionCase.Input] = []
            while next < inputs.count, inputs[next].t <= t {
                let input = inputs[next]
                switch input.kind {
                case "partial": await transcriber.hear(partial: input.text ?? "")
                case "final": await transcriber.hear(final: input.text ?? "")
                case "recogniser_end": await transcriber.endTurn()
                default: break
                }
                applied.append(input)
                next += 1
            }
            await pipeline.push(AudioFrame(audio: chunk))
            try await Task.sleep(for: settle)
            let chat = ((try? journal.transcript(scope)) ?? []).compactMap { entry -> String? in
                guard case let .turn(speaker, text) = entry.kind else { return nil }
                return "\(speaker == .user ? "user" : "canvas"): \(text)"
            }
            let shown = caption.value
            // One per input, or one per chunk when none arrived, so a rule can read the caption between inputs.
            for input in applied.isEmpty ? [nil] : applied.map(Optional.some) {
                snapshots.append(PerceptionSnapshot(
                    t: input?.t ?? t, input: input, state: "\(shown.state)",
                    partialTranscript: shown.partialTranscript, replyPlaying: replyAudio.contains { $0.contains(t) },
                    chat: chat))
            }
            t += frameSeconds
        }
        await pipeline.stop()
        states.cancel()
        return PerceptionReplayResult(snapshots: snapshots, missingAnswers: answers.missing,
                                      replyText: answers.streamedText)
    }

    static func describe(_ input: PerceptionCase.Input) -> String {
        var line = input.kind
        if let text = input.text { line += " \"\(text)\"" }
        if let silence = input.silence { line += " silence=\(silence)" }
        return line
    }

    /// From each `start` input until the next `stop`; a start with no stop stays open to the end.
    static func intervals(_ inputs: [PerceptionCase.Input], from start: String, to stop: String) -> [Range<Double>] {
        var intervals: [Range<Double>] = []
        var open: Double?
        for input in inputs {
            if input.kind == start, open == nil { open = input.t }
            if input.kind == stop, let start = open {
                intervals.append(start..<max(start, input.t))
                open = nil
            }
        }
        if let open { intervals.append(open..<Double.infinity) }
        return intervals
    }

    /// Partials move by up to the spread, keeping their order and staying between their neighbours.
    static func jittered(_ inputs: [PerceptionCase.Input],
                         _ jitter: (seed: UInt64, spreadMilliseconds: Double)?) -> [PerceptionCase.Input] {
        guard let jitter, jitter.spreadMilliseconds > 0 else { return inputs }
        var random = SeededRandom(seed: jitter.seed)
        var out = inputs
        for index in out.indices where out[index].kind == "partial" {
            let floor = index > 0 ? out[index - 1].t : 0
            let ceiling = index + 1 < out.count ? out[index + 1].t : out[index].t
            let moved = out[index].t + random.spread(jitter.spreadMilliseconds / 1_000)
            out[index].t = min(max(moved, floor), ceiling)
        }
        return out
    }
}

/// The replay's time in seconds after the case's `t0`.
final class ReplayClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0
    var now: Double { lock.withLock { seconds } }
    func set(_ t: Double) { lock.withLock { seconds = t } }

    /// Polls, so a cancelled call stops waiting.
    func wait(until t: Double) async throws {
        while now < t {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(1))
        }
    }
}

/// splitmix64: the same seed gives the same moves.
struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in `-limit...limit`.
    mutating func spread(_ limit: Double) -> Double {
        (Double(next() >> 11) / Double(1 << 53) * 2 - 1) * limit
    }
}

final class CaptionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var presentation = ConversationPresentation()
    init() { presentation.beginStarting() }
    var value: ConversationPresentation { lock.withLock { presentation } }
    func apply(_ state: ConversationState) { lock.withLock { presentation.apply(state) } }
}

struct ScriptedVoice: VoiceActivityClassifying {
    let speech: [Range<Double>]
    let clock: ReplayClock
    func classify(_ audio: CapturedAudio) async throws -> Bool {
        let now = clock.now
        return speech.contains { $0.contains(now) }
    }
}

/// The case's model calls, looked up by part and words, each answering after its recorded delay.
final class RecordedCalls: @unchecked Sendable {
    struct Timing {
        var firstOutput: Double?
        var done: Double
        var chunks: [(offset: Double, text: String)]
    }

    let clock: ReplayClock
    let end: Double
    private let replay: PerceptionCase
    private let scale: Double
    private let lock = NSLock()
    private var used: Set<Int> = []
    private var random: SeededRandom?
    private var spread = 0.0
    private(set) var missing: [String] = []
    private(set) var streamedText = ""

    init(_ replay: PerceptionCase, scale: Double, jitter: (seed: UInt64, spreadMilliseconds: Double)?,
         clock: ReplayClock) {
        self.replay = replay
        self.scale = scale
        self.clock = clock
        self.end = replay.end
        if let jitter {
            random = SeededRandom(seed: jitter.seed &+ 1)
            spread = jitter.spreadMilliseconds / 1_000
        }
    }

    /// The first unused recorded call for `part` and `words`; `nil` (and a missing line) when there is none.
    func take(_ part: String, words: String) -> (call: PerceptionCase.Call, timing: Timing)? {
        lock.withLock {
            let matches = replay.calls.indices.filter {
                replay.calls[$0].part == part && replay.calls[$0].words == words
            }
            guard let index = matches.first(where: { !used.contains($0) }) ?? matches.last else {
                missing.append("answer missing: \(part) \"\(words)\"")
                return nil
            }
            used.insert(index)
            let call = replay.calls[index]
            return (call, timing(call))
        }
    }

    /// The voice reply whose words the request carries, the longest match first.
    func takeReply(body: String) -> (call: PerceptionCase.Call, timing: Timing)? {
        let words = replay.calls.filter { $0.part == "voice_reply" && body.contains($0.words) }
            .map(\.words).max { $0.count < $1.count }
        return take("voice_reply", words: words ?? "<no recorded reply matches the request>")
    }

    func streamed(_ text: String) { lock.withLock { streamedText += text } }

    private func timing(_ call: PerceptionCase.Call) -> Timing {
        let override = replay.delays[call.part] ?? [:]
        var done = override["done"].map { $0 / 1_000 } ?? (call.done - call.started) * scale
        let recordedFirst = call.firstOutput.map { ($0 - call.started) * scale }
        let first = override["first_output"].map { $0 / 1_000 } ?? recordedFirst
        let shift = (first ?? 0) - (recordedFirst ?? 0)
        var chunks: [(Double, String)] = []
        var last = 0.0
        for raw in call.answer?["chunks"] as? [[String: Any]] ?? [] {
            let t = (raw["t"] as? NSNumber)?.doubleValue ?? call.done
            var offset = (t - call.started) * scale + shift
            if spread > 0 { offset += random?.spread(spread) ?? 0 }
            offset = max(offset, last)
            last = offset
            chunks.append((offset, raw["text"] as? String ?? ""))
        }
        done = max(done, last)
        return Timing(firstOutput: first, done: done, chunks: chunks)
    }
}

struct ReplayRouter: VoiceTurnRouting {
    struct Missing: Error {}
    let calls: RecordedCalls

    static func part(_ moment: JevCallMoment) -> String {
        switch moment {
        case .pause: "jev_turn_pause"
        case .final: "jev_turn"
        case .explain: "jev_turn_explain"
        case .early: "jev_turn_early"
        case .post: "jev_turn_post"
        }
    }

    func jevAnswers(_ moment: JevCallMoment, _ input: VoiceTurnRoutingInput) async throws -> JevAnswers? {
        let started = calls.clock.now
        guard let (call, timing) = calls.take(Self.part(moment), words: input.utterance) else { throw Missing() }
        guard let answer = call.answer else {
            // A call the log saw cancelled waits until it is cancelled again, or the window ends.
            try await calls.clock.wait(until: calls.end + 1)
            throw CancellationError()
        }
        try await calls.clock.wait(until: started + timing.done)
        return JevAnswers(recorded: answer)
    }
}

/// Streams a recorded voice reply as Anthropic SSE, each piece at its recorded offset.
struct ReplaySender: VoiceStreaming {
    let calls: RecordedCalls

    func stream(_ request: HTTPRequest) -> AsyncThrowingStream<String, Error> {
        let body = request.body.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let calls = self.calls
        return AsyncThrowingStream { continuation in
            let task = Task {
                let started = calls.clock.now
                guard let (_, timing) = calls.takeReply(body: body) else {
                    continuation.finish(throwing: ReplayRouter.Missing())
                    return
                }
                do {
                    for line in Self.open { continuation.yield(line) }
                    for chunk in timing.chunks {
                        try await calls.clock.wait(until: started + chunk.offset)
                        calls.streamed(chunk.text)
                        continuation.yield("event: content_block_delta")
                        continuation.yield(Self.delta(chunk.text))
                        continuation.yield("")
                    }
                    try await calls.clock.wait(until: started + timing.done)
                    for line in Self.close { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    static let open = [
        "event: message_start",
        #"data: {"type":"message_start","message":{"id":"replay","type":"message","role":"assistant","content":[],"usage":{"input_tokens":1,"output_tokens":1}}}"#,
        "",
        "event: content_block_start",
        #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
        "",
    ]

    static let close = [
        "event: content_block_stop",
        #"data: {"type":"content_block_stop","index":0}"#,
        "",
        "event: message_delta",
        #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":1}}"#,
        "",
        "event: message_stop",
        #"data: {"type":"message_stop"}"#,
        "",
    ]

    static func delta(_ text: String) -> String {
        let data = try? JSONSerialization.data(withJSONObject: [
            "type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": text],
        ] as [String: Any])
        return "data: " + (data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}")
    }
}
