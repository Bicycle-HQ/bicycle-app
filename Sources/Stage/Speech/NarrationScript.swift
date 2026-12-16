import Foundation

/// `[SCENE: name]` markers are never spoken; they are kept at zero length in `word-timestamps.json` so the animate stage knows where scenes start.
public enum NarrationScript {
    public struct Token: Sendable, Equatable {
        public let text: String
        public let scene: String?
    }

    public struct TimedWord: Encodable, Sendable, Equatable {
        public let text: String
        public let start: TimeInterval
        public let end: TimeInterval
        public let isMarker: Bool
        public let scene: String?

        private enum CodingKeys: String, CodingKey {
            case text, start, end, scene
            case isMarker = "is_marker"
        }
    }

    public struct TimestampFile: Encodable, Sendable {
        public let audioDuration: TimeInterval
        public let provider: String
        public let voiceID: String
        public let words: [TimedWord]

        public init(audioDuration: TimeInterval, provider: String, voiceID: String, words: [TimedWord]) {
            self.audioDuration = audioDuration
            self.provider = provider
            self.voiceID = voiceID
            self.words = words
        }

        private enum CodingKeys: String, CodingKey {
            case provider, words
            case audioDuration = "audio_duration_s"
            case voiceID = "voice_id"
        }
    }

    public static func spokenText(in narration: String) -> String {
        tokens(in: narration)
            .filter { $0.scene == nil }
            .map(\.text)
            .joined(separator: " ")
    }

    /// Uses the engine's `wordTimings` when given; otherwise each word's share of `duration` is its length.
    public static func timedWords(
        in narration: String, duration: TimeInterval, wordTimings: [NarrationWordTiming]? = nil
    ) -> [TimedWord] {
        let narrationTokens = tokens(in: narration)
        let spoken = narrationTokens.filter { $0.scene == nil }
        if let wordTimings, wordTimings.count == spoken.count {
            var next = 0
            var words: [TimedWord] = []
            for token in narrationTokens {
                if let scene = token.scene {
                    let at = next < wordTimings.count ? wordTimings[next].start : duration
                    words.append(TimedWord(text: token.text, start: at, end: at, isMarker: true, scene: scene))
                    continue
                }
                let timing = wordTimings[next]
                words.append(TimedWord(text: token.text, start: timing.start, end: timing.end,
                                       isMarker: false, scene: nil))
                next += 1
            }
            return words
        }

        let totalWeight = max(1, spoken.reduce(0) { $0 + max(1, $1.text.count) })
        var elapsed: TimeInterval = 0
        var words: [TimedWord] = []
        for token in narrationTokens {
            if let scene = token.scene {
                words.append(TimedWord(text: token.text, start: elapsed, end: elapsed, isMarker: true, scene: scene))
                continue
            }
            let span = duration * Double(max(1, token.text.count)) / Double(totalWeight)
            words.append(TimedWord(text: token.text, start: elapsed, end: elapsed + span, isMarker: false, scene: nil))
            elapsed += span
        }
        return words
    }

    public static func tokens(in narration: String) -> [Token] {
        let marker = try! NSRegularExpression(pattern: #"\[SCENE:\s*([^\]]+)\]"#)
        let range = NSRange(narration.startIndex..., in: narration)
        var result: [Token] = []
        var cursor = narration.startIndex
        for match in marker.matches(in: narration, range: range) {
            guard let full = Range(match.range, in: narration),
                  let nameRange = Range(match.range(at: 1), in: narration) else { continue }
            result += narration[cursor..<full.lowerBound].split(whereSeparator: \.isWhitespace)
                .map { Token(text: String($0), scene: nil) }
            let name = narration[nameRange].trimmingCharacters(in: .whitespacesAndNewlines)
            result.append(Token(text: String(narration[full]), scene: name))
            cursor = full.upperBound
        }
        result += narration[cursor...].split(whereSeparator: \.isWhitespace)
            .map { Token(text: String($0), scene: nil) }
        return result
    }
}
