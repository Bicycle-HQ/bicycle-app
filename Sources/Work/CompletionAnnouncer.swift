import Base
import Runtime
import KnowledgeBase
import Foundation

/// Speak now, hold, or drop a finished agent's announcement. Only `.listening` is a gap;
/// `.off` drops what is held, since replaying it into the next conversation has no context.
public struct CompletionAnnouncer: Sendable, Equatable {
    /// A short form too, so several due at one gap become one summary, not a monologue.
    public struct Announcement: Sendable, Equatable {

        /// First sentence of `full` unless the caller had a better one.
        public let headline: String

        public let full: String

        /// Spoken, so cut at a word boundary with no ellipsis; TTS engines stumble on "…".
        public static let maxHeadlineCharacters = 80

        /// Set only for an answerable question (a permission request id); `withdraw(matching:)` matches on it.
        public let id: String?

        public init(full: String, headline: String? = nil, id: String? = nil) {
            self.full = full
            self.id = id
            self.headline = Self.clip(headline ?? Self.firstSentence(of: full))
        }

        /// Requires whitespace after the mark so "README.md" and "0.89" stay one sentence.
        private static func firstSentence(of text: String) -> String {
            var index = text.startIndex
            while index < text.endIndex {
                let character = text[index]
                let next = text.index(after: index)
                if character == "." || character == "?" || character == "!" {
                    if next == text.endIndex || text[next].isWhitespace {
                        return String(text[text.startIndex..<next])
                    }
                }
                index = next
            }
            return text
        }

        private static func clip(_ text: String) -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > maxHeadlineCharacters else { return trimmed }
            let window = trimmed.prefix(maxHeadlineCharacters)
            guard let lastSpace = window.lastIndex(of: " ") else { return String(window) }
            return String(window[window.startIndex..<lastSpace])
        }
    }

    private var pending: [Announcement] = []

    /// The announcements behind the last release, so the caller can `reinstate` them; read before any await.
    public private(set) var lastReleased: [Announcement] = []

    public init() {}

    public enum Route: Sendable, Equatable {
        case speakNow
        /// Someone is mid-turn: keep it for the next gap, never discard it.
        case hold
        case drop
    }

    /// With no live conversation there is nobody to interrupt, so speak now whatever the stale state says.
    public static func route(state: ConversationState, live: Bool) -> Route {
        guard live else { return .speakNow }
        switch state {
        case .listening: return .speakNow
        case .off: return .drop
        case .hearing, .thinking, .speaking, .confirming: return .hold
        }
    }

    /// Lets callers and tests tell held from dropped.
    public var pendingCount: Int { pending.count }

    public mutating func submit(_ announcement: Announcement, state: ConversationState) -> [String] {
        pending.append(announcement)
        return release(on: state)
    }

    public mutating func stateChanged(to state: ConversationState) -> [String] {
        release(on: state)
    }

    private mutating func release(on state: ConversationState) -> [String] {
        switch state {
        case .listening:
            let due = pending
            pending.removeAll()
            guard !due.isEmpty else { return [] }
            lastReleased = due
            // One is spoken whole; two or more become one summary sentence.
            if due.count == 1 { return [due[0].full] }
            return [Self.summary(of: due)]
        case .off:
            // Discarded, not deferred; see the type's doc.
            pending.removeAll()
            lastReleased = []
            return []
        case .hearing, .thinking, .speaking, .confirming:
            return []
        }
    }

    /// Also cleans `pending` and `lastReleased`, so a held question is not asked again after it was answered.
    public mutating func withdraw(matching id: String) {
        pending.removeAll { $0.id == id }
        lastReleased.removeAll { $0.id == id }
    }

    public mutating func reinstate(_ announcements: [Announcement]) {
        guard !announcements.isEmpty else { return }
        pending.insert(contentsOf: announcements, at: 0)
    }

    /// Past five, the count carries more than the content would.
    public static let maxSummaryHeadlines = 5

    private static func summary(of announcements: [Announcement]) -> String {
        let shown = announcements.prefix(maxSummaryHeadlines)
        var parts = [count(announcements.count).capitalizedFirst + " came back."]
        parts.append(contentsOf: shown.map(\.headline).map(terminated))
        let remaining = announcements.count - shown.count
        if remaining > 0 { parts.append("And \(count(remaining)) more.") }
        parts.append("The details are on the board.")
        return parts.joined(separator: " ")
    }

    /// Words up to five, digits after.
    private static func count(_ n: Int) -> String {
        switch n {
        case 1: "one"
        case 2: "two"
        case 3: "three"
        case 4: "four"
        case 5: "five"
        default: "\(n)"
        }
    }

    /// Keeps an existing sentence mark so a question stays a question.
    private static func terminated(_ headline: String) -> String {
        guard let last = headline.last else { return headline }
        return (last == "." || last == "?" || last == "!") ? headline : headline + "."
    }

    /// Longer than `Announcement.maxHeadlineCharacters`: this is the whole report, also the notification body.
    public static let maxHeadlineSentenceCharacters = 120

    public static let maxSpokenBlockerCharacters = 80

    /// `nil` without digest prose: an unfinished card, a failure, or a blank summary.
    public static func headline(for state: OutcomeCard.State) -> String? {
        guard case let .ready(digest) = state else { return nil }
        return sentence(of: digest)
    }

    /// The digest's own sentence, plus status and first blocker only when they change what the listener does.
    /// `nil` for `.failed` and `.interrupted`: those use `failure(of:)`.
    public static func text(for state: OutcomeCard.State) -> Announcement? {
        guard case let .ready(digest) = state else { return nil }

        guard let sentence = sentence(of: digest) else {
            // No prose to read back; fall back to pointing at the card.
            return digest.completionStatus == .completed
                ? Announcement(full: "That task is complete. I added the result to the board.")
                : Announcement(full: "The session finished. Check the outcome card for the result.")
        }

        var full = sentence
        // `.warning` means not completed and it matters; `.note` is a turn nobody asked anything of.
        if case .warning = OutcomeCard.headerLine(for: digest), digest.completionStatus != .completed {
            full = stripTerminator(sentence) + " — reported \(digest.completionStatus.rawValue)."
        }
        if let blocker = digest.firstRealBlocker {
            full += " Blocked: \(terminated(ellipsized(blocker, to: maxSpokenBlockerCharacters)))"
        }
        // A summary of several has no room for the clauses.
        return Announcement(full: full, headline: sentence)
    }

    /// Said only when the person chose to hear failures; the reason is read on the board.
    public static func failure(of sessionName: String) -> Announcement {
        Announcement(full: "\(sessionName) did not finish. The reason is on the board.")
    }

    /// Splits on ". " so "README.md" and "0.89" stay one sentence.
    private static func sentence(of digest: Digest) -> String? {
        let summary = digest.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { return nil }
        let first: String
        if let stop = summary.range(of: ". ") {
            first = String(summary[summary.startIndex..<stop.lowerBound]) + "."
        } else {
            first = summary
        }
        return ellipsized(first, to: maxHeadlineSentenceCharacters)
    }

    /// Marks the cut with "…" because this text is also read, unlike `Announcement.clip`.
    private static func ellipsized(_ text: String, to limit: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let window = trimmed.prefix(limit - 1)
        guard let lastSpace = window.lastIndex(of: " ") else { return String(window) + "…" }
        return String(window[window.startIndex..<lastSpace]) + "…"
    }

    private static func stripTerminator(_ text: String) -> String {
        guard let last = text.last, last == "." || last == "?" || last == "!" else { return text }
        return String(text.dropLast())
    }
}

private extension String {
    /// `capitalized` would turn "PR" into "Pr".
    var capitalizedFirst: String {
        guard let first else { return self }
        return String(first).uppercased() + dropFirst()
    }
}
