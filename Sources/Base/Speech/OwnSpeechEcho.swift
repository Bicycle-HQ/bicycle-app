import Foundation
import Synchronization

/// Whether heard words are Canvas's own recent reply heard back through the speakers.
public enum OwnSpeechEcho {

    /// Echo is only what played this long before the heard words began, on the audio clock. Seconds.
    public static let lookback: TimeInterval = 3.0
    /// Heard words may run this far ahead of the estimated playback clock. Seconds.
    public static let lead: TimeInterval = 0.3
    /// Share of heard words that must match the window, in order, for echo.
    public static let minimumShare = 0.5
    /// One heard word in this many may be misheard.
    public static let wordsPerMiss = 3
    /// From this share up, a heard text that is not echo is unsure rather than the person.
    public static let unsureShare = 0.3

    /// Always the person's, even when Canvas said them. Mirrors `BargeInGate.singleWordInterruptions`.
    public static let controlWords: Set<String> = [
        "cancel", "enough", "hold", "no", "nope", "pause", "stop", "wait",
        "yeah", "yep", "yes",
    ]

    /// Listening noises that never interrupt while Canvas speaks.
    public static let backchannels: Set<String> = ["ah", "hmm", "huh", "mhm", "mm", "oh", "ok", "okay", "uh", "um"]

    public enum Verdict: Sendable, Equatable {
        case echo
        /// The person's words, with any echoed opening removed.
        case person(String)
        /// Some words match what just played, too few to call echo: the barge-in waits one more partial.
        case unsure(String)

        /// The person's words, sure or not; nil for echo.
        public var personWords: String? {
            switch self {
            case .echo: nil
            case .person(let words), .unsure(let words): words
            }
        }
    }

    /// The verdict for `heard` against the words played in its window, and the share of heard words that matched.
    public static func judge(heard: String, window: [String]) -> (verdict: Verdict, share: Double) {
        let heardTokens = tokens(heard)
        let heardWords = heardTokens.map(\.word)
        guard !heardWords.isEmpty, !window.isEmpty else { return (.person(heard), 0) }
        // Under a run's length, order says nothing: a short partial is echo when its words were just played.
        let matched = heardWords.count < wordsPerMiss
            ? heardWords.map { word in window.contains { SpokenWords.alike(word, $0) } }
            : aligned(heardWords, window)
        let share = Double(matched.filter { $0 }.count) / Double(heardWords.count)
        if heardWords.contains(where: controlWords.contains) { return (.person(heard), share) }
        if heardWords.allSatisfy(backchannels.contains) || passes(matched[...]) { return (.echo, share) }
        // One turn can open with echo and go on as the person.
        for end in stride(from: heardWords.count - 1, through: 2, by: -1)
        where matched[end - 1] && matched[..<end].filter({ $0 }).count >= 2 && passes(matched[..<end]) {
            let rest = heard[heardTokens[end].range.lowerBound...]
            return (.person(rest.trimmingCharacters(in: .whitespacesAndNewlines)), share)
        }
        return (heardWords.count >= wordsPerMiss && share >= unsureShare ? .unsure(heard) : .person(heard), share)
    }

    static func passes(_ matched: ArraySlice<Bool>) -> Bool {
        let hits = matched.filter { $0 }.count
        let misses = matched.count - hits
        return Double(hits) / Double(matched.count) >= minimumShare
            && misses <= (matched.count + wordsPerMiss - 1) / wordsPerMiss
    }

    /// Which heard words match window words in order (longest common subsequence under `alike`).
    static func aligned(_ heard: [String], _ window: [String]) -> [Bool] {
        var table = [[Int]](repeating: [Int](repeating: 0, count: window.count + 1), count: heard.count + 1)
        for i in heard.indices {
            for j in window.indices {
                table[i + 1][j + 1] = SpokenWords.alike(heard[i], window[j])
                    ? table[i][j] + 1 : max(table[i][j + 1], table[i + 1][j])
            }
        }
        var matched = [Bool](repeating: false, count: heard.count)
        var i = heard.count, j = window.count
        while i > 0, j > 0 {
            if SpokenWords.alike(heard[i - 1], window[j - 1]), table[i][j] == table[i - 1][j - 1] + 1 {
                matched[i - 1] = true; i -= 1; j -= 1
            } else if table[i - 1][j] >= table[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return matched
    }

    /// `words` with ranges, so kept words are cut from the heard string as written.
    static func tokens(_ text: String) -> [(word: String, range: Range<String.Index>)] {
        var result: [(word: String, range: Range<String.Index>)] = []
        var index = text.startIndex
        func isSeparator(_ c: Character) -> Bool {
            !c.isLetter && !c.isNumber && c != "'" && c != "\u{2019}"
        }
        while index < text.endIndex {
            guard !isSeparator(text[index]) else { index = text.index(after: index); continue }
            var end = index
            while end < text.endIndex, !isSeparator(text[end]) { end = text.index(after: end) }
            let token = text[index..<end].lowercased()
            if let head = token.split(whereSeparator: { $0 == "'" || $0 == "\u{2019}" }).first {
                result.append((String(head), index..<end))
            }
            index = end
        }
        return result
    }


}

/// What Canvas played recently, as a timeline of texts recorded when their audio starts and cut to what played.
public final class RecentSpeech: Sendable {
    public enum Source: String, Sendable { case partial, final }

    private struct Played {
        var text: String
        let startedAt: Date
        var endedAt: Date?
    }

    private struct State {
        var played: [Played] = []
        /// So a text is logged once per source.
        var lastLogged = ""
    }

    /// How long played text is kept, beyond the capture delay. Seconds.
    public static let memory: TimeInterval = 10
    /// Speaking rate assumed for text still playing. Seconds per word.
    public static let secondsPerWord: TimeInterval = 0.4
    public static let maximumCaptureDelay: TimeInterval = 5

    private let state = Mutex(State())
    private let now: @Sendable () -> Date
    /// Current mic-to-recogniser delay in seconds; echo arrives on the audio clock.
    private let captureDelay: @Sendable () -> TimeInterval

    public init(now: @escaping @Sendable () -> Date = { Date() },
                captureDelay: @escaping @Sendable () -> TimeInterval = { 0 }) {
        self.now = now
        self.captureDelay = captureDelay
    }

    /// Called when the text's audio starts.
    public func record(_ text: String) {
        let at = now()
        let keep = Self.memory + delay
        state.withLock { state in
            close(&state, at: at)
            state.played.removeAll { ($0.endedAt ?? at) < at.addingTimeInterval(-keep) }
            state.played.append(Played(text: text, startedAt: at))
        }
    }

    /// A cut text keeps only its played part; unknown when the player counted no frames.
    public func cut(_ playback: UtterancePlayback) {
        guard playback.outcome == .cut, playback.framesGenerated > 0 else { return }
        let at = now()
        state.withLock { state in
            guard let index = state.played.lastIndex(where: { $0.text == playback.text }) else { return }
            state.played[index].text = playback.playedPrefix
            if state.played[index].endedAt == nil { state.played[index].endedAt = at }
        }
    }

    public func setPlaying(_ playing: Bool) {
        guard !playing else { return }
        let at = now()
        state.withLock { close(&$0, at: at) }
    }

    /// The one echo verdict, read by the barge-in (partials) and the turn (finals). `startedAt` is when the
    /// recogniser gave the first heard words; nil means now.
    public func verdict(heard: String, startedAt: Date?, source: Source) -> OwnSpeechEcho.Verdict {
        let at = now()
        let shift = delay
        let lower = min(startedAt ?? at, at).addingTimeInterval(-shift - OwnSpeechEcho.lookback)
        let upper = at.addingTimeInterval(-shift + OwnSpeechEcho.lead)
        let window = state.withLock { state in
            state.played.flatMap { Self.words($0).filter { $0.at >= lower && $0.at <= upper }.map(\.word) }
        }
        let (verdict, share) = OwnSpeechEcho.judge(heard: heard, window: window)
        guard !window.isEmpty, !heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return verdict }
        let fresh = state.withLock { state in
            guard state.lastLogged != source.rawValue + heard else { return false }
            state.lastLogged = source.rawValue + heard
            return true
        }
        if fresh {
            let kept: String
            switch verdict {
            case .echo: kept = ""
            case .person(let words), .unsure(let words): kept = words
            }
            Trace.line("own speech verdict source=\(source.rawValue) heard=\"\(Self.flat(heard))\""
                       + " window=\"\(Self.flat(window.joined(separator: " ")))\""
                       + " share=\(String(format: "%.2f", share))"
                       + " result=\(Self.name(verdict)) kept=\"\(Self.flat(kept))\"")
        }
        return verdict
    }

    private var delay: TimeInterval { min(max(captureDelay(), 0), Self.maximumCaptureDelay) }

    private func close(_ state: inout State, at: Date) {
        if let last = state.played.indices.last, state.played[last].endedAt == nil { state.played[last].endedAt = at }
    }

    /// Each word with its estimated play time: spread over the text's span, or at the assumed rate while playing.
    private static func words(_ played: Played) -> [(word: String, at: Date)] {
        // Timed per written word: "13154" takes one word's time however many spoken words it becomes.
        let written = played.text.split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "\u{2019}" }.map(String.init)
        guard !written.isEmpty else { return [] }
        let step = played.endedAt.map { $0.timeIntervalSince(played.startedAt) / Double(written.count) } ?? secondsPerWord
        return written.enumerated().flatMap { index, word in
            SpokenWords.words(word).map { ($0, played.startedAt.addingTimeInterval(Double(index) * step)) }
        }
    }

    private static func name(_ verdict: OwnSpeechEcho.Verdict) -> String {
        switch verdict {
        case .echo: "echo"
        case .person: "person"
        case .unsure: "unsure"
        }
    }

    private static func flat(_ text: String) -> String {
        String(text.replacingOccurrences(of: "\n", with: " ").prefix(160))
    }
}
