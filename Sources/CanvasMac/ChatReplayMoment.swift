import Base
import Compose
import Foundation
import Runtime
import Work

struct ReplayMoment: Sendable, Equatable {
    let sessionID: String
    let topic: String
    let hardMoment: String
    let turns: [Int]
    let visualForm: String
    let why: String
}

enum ChatReplayMoment {
    static let timeout: Duration = .seconds(15)

    static let system = """
    You choose one past chat between a person and their coding agent, for a tour of Bicycle. Bicycle replays \
    the chosen part of that chat on a board: as voice, and as the visual form that fits the answer (a flow, a \
    comparison, a table, a step player). Choose the chat where the replay helps the person most.

    The question for each chat: how hard did the agent have to work to get complicated information across to \
    the person, in a back-and-forth where the two worked something out together? Choose a chat where \
    understanding was the hard part.

    The replay shows only one or two moments. Choose a chat with at least one moment where voice and a \
    visual together are clearly better than the text: a flow, a comparison, an architecture, or a before and \
    after. A chat with no such moment is a worse choice, however hard its explanations were.

    Judge the meaning, not the words. These things make a chat a better choice:
    - The person asked why, how something works, or what the agent meant, more than once.
    - The agent's replies were long explanations of a mechanism, a design or a trade-off (not status, file \
    lists or code).
    - The person misunderstood, asked again, or corrected the agent, or the agent corrected itself.
    - A decision depended on understanding a mechanism or a trade-off.
    - The content has a structure that a picture shows better than text: a flow, states, a comparison, an \
    architecture, numbers that interact.
    These things make a chat a worse choice:
    - Most of the chat is build, run, fix or status loops ("build it", "run it", "is it done", "fix this").
    - Most of the chat is single questions with quick answers, with no work together.
    - The material is private: pitch decks, applications, money figures, names of investors or other people, \
    personal finance. The internals of the person's own product or code are not private.

    The stretch must start at the turn where the person states the question or the task that the stretch \
    answers. Never start it at a short follow-up such as "continue", "yes", "go on" or "ok": start at the \
    earlier turn that asked.

    Choose only turns that have a text reply. A turn whose AGENT line says "(none: no text reply" or whose \
    outline entry starts with "(no reply)" has no answer to replay: never put it in "turns". When the turn \
    that asked has no text reply, start at the first later turn that has one.

    Each chat below is a digest. A long chat shows its opening, its densest explanation stretch, and a \
    one-line outline of the other turns. Turn numbers are in square brackets.

    Return only this JSON object, with no other text:
    {"chat": <the number of the chosen chat>,
     "topic": "<one line in plain English, no private details>",
     "hard_moment": "<what the person had to understand, one line, in your own words, no private details>",
     "turns": [<the turn numbers of that stretch, 2 to 8 turns, in order>],
     "visual_form": "<flow | comparison | table | step player | state machine | timeline | ...> and one clause \
    on what it would show",
     "why": "<one sentence on why this chat fits, in plain English>",
     "ranking": [{"chat": <number>, "score": <0 to 10>, "private": <true or false>}]}
    """

    /// nil on no route, failure, timeout or an unknown chat. A pick with too few replied turns is retried up to `retries` times.
    @MainActor
    static func pick(_ digests: [ChatDigest]) async -> (digest: ChatDigest, moment: ReplayMoment)? {
        var pool = digests
        for attempt in 0...retries {
            guard !pool.isEmpty else { return nil }
            switch await pickOnce(pool) {
            case let .picked(digest, moment):
                return (digest, moment)
            case .failed:
                return nil
            case let .tooFewTurns(digest):
                pool.removeAll { $0.sessionID == digest.sessionID }
                Trace.line("chat replay moment rejected session=\(digest.sessionID) reason=too_few_replied_turns "
                           + "attempt=\(attempt + 1) left=\(pool.count)")
            }
        }
        return nil
    }

    static let retries = 1

    @MainActor
    private static func pickOnce(_ digests: [ChatDigest]) async -> Parsed {
        let user = digests.enumerated().map { index, digest in
            ChatDigests.compact(digest, number: index + 1)
        }.joined(separator: "\n\n---\n\n")
        let started = Date()
        let reply: String? = await withTaskGroup(of: String?.self) { group in
            group.addTask { await ChatReplayScript.authoringText(system: system, user: user, board: nil,
                                                                 component: "chat-replay.moment") }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        guard let reply else {
            Trace.line("chat replay moment failed reason=no-reply-or-timeout chats=\(digests.count) "
                       + "chars=\(user.count) ms=\(ms)")
            return .failed
        }
        let parsed = parse(reply, digests: digests)
        switch parsed {
        case .failed:
            Trace.line("chat replay moment failed reason=unreadable chats=\(digests.count) ms=\(ms) "
                       + "reply=\"\(String(reply.prefix(160)).replacingOccurrences(of: "\n", with: " "))\"")
        case let .picked(_, moment):
            Trace.line("chat replay moment picked session=\(moment.sessionID) ms=\(ms) chats=\(digests.count) "
                       + "chars=\(user.count) turns=\(moment.turns.map(String.init).joined(separator: ","))"
                       + " form=\"\(moment.visualForm)\" hard=\"\(moment.hardMoment)\""
                       + " why=\"\(moment.why)\"")
        case .tooFewTurns:
            break
        }
        return parsed
    }

    enum Parsed {
        case picked(ChatDigest, ReplayMoment)
        case tooFewTurns(ChatDigest)
        case failed
    }

    static let startLookBack = 3

    /// Under four words: "Continue.", "yes", "ok".
    static func isShortFollowUp(_ message: String) -> Bool {
        message.split(whereSeparator: { $0.isWhitespace }).count < 4
    }

    /// A stretch starting at a short follow-up moves back to the nearest turn that says something. `turns` are 1-based.
    static func startAtQuestion(_ turns: [Int], messages: [String], replied: Set<Int>? = nil) -> [Int] {
        guard let first = turns.first, messages.indices.contains(first - 1),
              isShortFollowUp(messages[first - 1]) else { return turns }
        let lowest = max(1, first - startLookBack)
        guard lowest < first,
              let start = (lowest..<first).reversed().first(where: {
                  !isShortFollowUp(messages[$0 - 1]) && (replied?.contains($0) ?? true)
              }) else {
            Trace.line("chat replay moment start kept at=\(first): no earlier turn within \(startLookBack) says more")
            return turns
        }
        Trace.line("chat replay moment start moved from=\(first) to=\(start)")
        return [start] + turns
    }

    /// Reads the first `{` to the last `}`. Turns without a text reply are dropped.
    static func parse(_ reply: String, digests: [ChatDigest]) -> Parsed {
        guard let open = reply.firstIndex(of: "{"), let close = reply.lastIndex(of: "}"), open < close else { return .failed }
        let json = String(reply[open...close])
        let data = json.data(using: .utf8)
        let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            ?? ChatReplayScript.balancedBrackets(json).data(using: .utf8)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        guard let object else { return .failed }
        let number = (object["chat"] as? NSNumber)?.intValue ?? Int(object["chat"] as? String ?? "")
        guard let number, digests.indices.contains(number - 1) else { return .failed }
        let digest = digests[number - 1]
        if let ranking = object["ranking"] as? [[String: Any]] {
            for row in ranking {
                let chat = (row["chat"] as? NSNumber)?.intValue ?? 0
                let session = digests.indices.contains(chat - 1) ? digests[chat - 1].sessionID : "?"
                Trace.line("chat replay moment rank chat=\(chat) session=\(session) "
                           + "score=\((row["score"] as? NSNumber)?.doubleValue ?? -1) "
                           + "private=\((row["private"] as? Bool) ?? false)")
            }
        }
        func text(_ key: String, _ limit: Int) -> String {
            let raw = (object[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return ChatRedaction.redact(String(raw.prefix(limit))).text
        }
        var turns = (object["turns"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.intValue ?? Int($0 as? String ?? "") }
            .filter { $0 >= 1 && $0 <= digest.personTurnCount }
        let replied = digest.repliedTurns
        let picked = turns.count
        for turn in turns where !replied.contains(turn) {
            Trace.line("guide tour v2 chat turn dropped session=\(digest.sessionID) turn=\(turn) reason=no_reply")
        }
        turns = turns.filter(replied.contains)
        turns = startAtQuestion(turns, messages: digest.personMessages, replied: replied)
        if turns.count < min(2, picked) {
            Trace.line("guide tour v2 chat turns too few session=\(digest.sessionID) picked=\(picked) "
                       + "kept=\(turns.count)")
            return .tooFewTurns(digest)
        }
        return .picked(digest, ReplayMoment(sessionID: digest.sessionID, topic: text("topic", 200),
                                     hardMoment: text("hard_moment", 300), turns: Array(turns.prefix(12)),
                                     visualForm: text("visual_form", 200), why: text("why", 300)))
    }
}
