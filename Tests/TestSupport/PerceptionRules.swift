import Foundation

/// The rules a perception replay checks on what the person saw (`scripts/replay-perception/README.md`).
public enum PerceptionRules {
    public struct Violation: Sendable, CustomStringConvertible {
        public var rule: String
        public var message: String
        public var description: String { "\(rule): \(message)" }
    }

    public static let all = ["words-reach-caption", "one-row-per-turn", "own-voice-not-caption"]

    public static func check(_ result: PerceptionReplayResult) -> [Violation] {
        wordsReachCaption(result.snapshots) + oneRowPerTurn(result.snapshots)
            + ownVoiceNotCaption(result.snapshots, reply: result.replyText)
    }

    /// How long the chain may take to show a partial: one barge-in decision, a few chunks.
    public static let captionGrace = 0.5

    /// From a partial with new words until that turn's final, the caption shows them, after `captionGrace`.
    static func wordsReachCaption(_ snapshots: [PerceptionSnapshot]) -> [Violation] {
        var partials: [(t: Double, words: String)] = []
        for (index, snapshot) in snapshots.enumerated() {
            switch snapshot.input?.kind {
            case "final": partials = []; continue
            case "partial":
                let words = (snapshot.input?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !words.isEmpty { partials.append((snapshot.t, words)) }
            default: break
            }
            // A later partial may revise the due one; showing any of them is following the person.
            // Partials in the same microphone chunk reach the caption together.
            let sameChunk = snapshots[(index + 1)...].prefix { $0.t < snapshot.t + PerceptionReplay.frameSeconds }
                .compactMap { $0.input?.kind == "partial" ? $0.input?.text : nil }
            guard let due = partials.lastIndex(where: { $0.t + captionGrace <= snapshot.t }),
                  !(partials[due...].map(\.words) + sameChunk).contains(where: { snapshot.partialTranscript.contains($0) })
            else { continue }
            let words = partials[due].words, heardAt = partials[due].t
            return [Violation(rule: "words-reach-caption",
                              message: "\"\(words)\" (heard at \(heardAt)) is not in the caption\n"
                                  + around(snapshots, index))]
        }
        return []
    }

    /// Words joined onto an unanswered turn update its row; they never add a second one.
    static func oneRowPerTurn(_ snapshots: [PerceptionSnapshot]) -> [Violation] {
        for (index, snapshot) in snapshots.enumerated() {
            let speakers = snapshot.chat.map { $0.prefix { $0 != ":" } }
            if zip(speakers, speakers.dropFirst()).contains(where: { $0 == "user" && $1 == "user" }) {
                return [Violation(rule: "one-row-per-turn",
                                  message: "two user rows with no reply between\n" + around(snapshots, index))]
            }
        }
        return []
    }

    /// While reply audio plays, the caption never shows the reply's words.
    static func ownVoiceNotCaption(_ snapshots: [PerceptionSnapshot], reply: String) -> [Violation] {
        let replyWords = Set(words(reply))
        for (index, snapshot) in snapshots.enumerated() where snapshot.replyPlaying {
            let shown = words(snapshot.partialTranscript)
            guard shown.count >= 3, shown.allSatisfy(replyWords.contains) else { continue }
            return [Violation(rule: "own-voice-not-caption",
                              message: "the caption shows Bicycle's own words\n" + around(snapshots, index))]
        }
        return []
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" }.map(String.init)
    }

    /// The snapshots before and after `index`, the failing one marked.
    static func around(_ snapshots: [PerceptionSnapshot], _ index: Int) -> String {
        snapshots.indices.filter { abs($0 - index) <= 3 }
            .map { ($0 == index ? "  > " : "    ") + snapshots[$0].description }
            .joined(separator: "\n")
    }
}
