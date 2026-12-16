import Base
import Foundation

/// What `InterruptionController` did with one non-empty partial, and the state it decided on.
public struct BargeInDecision: Sendable, Equatable {
    public enum Route: String, Sendable { case pending, armed, none }
    public enum Outcome: String, Sendable {
        case fired
        /// Below the gate's bar (two words or a control word), or the gate already fired this window.
        case gateIgnored = "gate-ignored"
        case noVoice = "no-voice"
        case unarmed
    }

    public let route: Route
    public let outcome: Outcome
    public let armed: Bool
    public let armedBySpeechQueue: Bool
    public let voiceRecency: Int
    public let pending: Bool
    public let playing: Bool
    public let text: String

    public init(route: Route, outcome: Outcome, armed: Bool, armedBySpeechQueue: Bool,
                voiceRecency: Int, pending: Bool, playing: Bool, text: String) {
        self.route = route
        self.outcome = outcome
        self.armed = armed
        self.armedBySpeechQueue = armedBySpeechQueue
        self.voiceRecency = voiceRecency
        self.pending = pending
        self.playing = playing
        self.text = text
    }
}

extension BargeInDecision {
    /// Tells the person's interruption from Canvas's own echo; counts and flags only, the partial never leaves the machine.
    public func productProperties(textAgeMs: Int) -> [String: ProductEventValue] {
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }
        return [
            "barge_in_route": .string(route.rawValue),
            "barge_in_text_age_ms": .int(textAgeMs),
            "barge_in_voice_recency": .int(voiceRecency),
            "barge_in_armed_by_queue": .bool(armedBySpeechQueue),
            "barge_in_pending": .bool(pending),
            "barge_in_playing": .bool(playing),
            "barge_in_word_count": .int(words.count),
            "barge_in_control_word": .bool(
                words.count == 1 && BargeInGate.singleWordInterruptions.contains(String(words[0]))),
        ]
    }
}

/// One line per change, so a partial repeated every chunk does not flood the log. `textAge`: a
/// barge-in on words seconds old was not the person starting to talk.
public struct BargeInDecisionTrace: Sendable {
    private var last: BargeInDecision?
    private var text = ""
    private var textSince: TimeInterval = 0

    public init() {}

    /// `now` is `ProcessInfo.systemUptime`, the clock of every `t=` stamp.
    public mutating func line(for decision: BargeInDecision, now: TimeInterval) -> String? {
        let trimmed = decision.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != text {
            text = trimmed
            textSince = now
        }
        guard !trimmed.isEmpty, decision != last else { return nil }
        last = decision
        let age = Int(((now - textSince) * 1000).rounded())
        return String(
            format: "bargeIn decide t=%.0f route=%@ outcome=%@ armed=%@ queue=%@ recency=%d "
                + "pending=%@ playing=%@ textAge=%dms partial=\"%@\"",
            now * 1000, decision.route.rawValue, decision.outcome.rawValue,
            yesNo(decision.armed), yesNo(decision.armedBySpeechQueue), decision.voiceRecency,
            yesNo(decision.pending), yesNo(decision.playing), age,
            trimmed.replacingOccurrences(of: "\n", with: " "))
    }

    public func textAgeMilliseconds(now: TimeInterval) -> Int {
        Int(((now - textSince) * 1000).rounded())
    }

    private func yesNo(_ value: Bool) -> String { value ? "y" : "n" }
}

/// The reply's level as it leaves the player, read beside `nearEnd` to see how much echo the canceller removed.
public struct FarEndLevelMeter: Sendable {
    public let windowSeconds: Double
    private var seconds: Double = 0
    private var weightedDB: Double = 0
    private var peak: Float = -.greatestFiniteMagnitude

    public init(windowSeconds: Double = 2.5) {
        self.windowSeconds = windowSeconds
    }

    public mutating func observe(rms: Float, frames: Int, sampleRate: Double) -> String? {
        guard frames > 0, sampleRate > 0 else { return nil }
        let duration = Double(frames) / sampleRate
        let db = NearEndLevelMeter.decibels(rms: rms)
        seconds += duration
        weightedDB += Double(db) * duration
        peak = max(peak, db)
        return seconds >= windowSeconds ? flush() : nil
    }

    /// Called when a reply ends so a short reply is still reported.
    public mutating func flush() -> String? {
        guard seconds > 0 else { return nil }
        let line = String(format: "farEnd seconds=%.2f rms mean=%.1f peak=%.1f dBFS",
                          seconds, weightedDB / seconds, peak)
        seconds = 0
        weightedDB = 0
        peak = -.greatestFiniteMagnitude
        return line
    }
}
