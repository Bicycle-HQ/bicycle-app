import Base
import Foundation

/// The repository's branch, tickets, open PRs and handover state, so the model can resolve misheard
/// names. Read once per conversation, rendered above the cache boundary.
public struct CurrentState: Sendable, Equatable {

    /// The head branch is carried because branch names are often what gets misheard.
    public struct PullRequest: Sendable, Equatable {
        public let number: Int
        public let title: String
        public let headRefName: String

        public init(number: Int, title: String, headRefName: String) {
            self.number = number
            self.title = title
            self.headRefName = headRefName
        }
    }

    public let branch: String
    public let tickets: [String]
    /// Empty means none found; an unavailable query is kept distinct so the voice never claims there are no PRs.
    public let pullRequests: [PullRequest]
    public let pullRequestsAvailable: Bool
    public let whereTheCodeIs: String?

    public init(branch: String, tickets: [String] = [],
                pullRequests: [PullRequest] = [], pullRequestsAvailable: Bool = true,
                whereTheCodeIs: String? = nil) {
        self.branch = branch
        self.tickets = tickets
        self.pullRequests = pullRequests
        self.pullRequestsAvailable = pullRequestsAvailable
        self.whereTheCodeIs = whereTheCodeIs
    }

    // MARK: - The render

    /// Load-bearing and first: without it the model treats the branch and ticket list as decoration.
    public static let preface = """
        Current state of the repository, for resolving what the person names \
        — a misheard "pier 22" is PR #22 when that is the only open pull \
        request.
        """

    /// In the cached prefix of every request, so its size is paid every turn.
    public static let maximumRenderedCharacters = 2048

    /// Empty sections are omitted. Over the ceiling, the handover goes first, then PRs from the
    /// list's end.
    public func render() -> String {
        var sections: [String] = [Self.preface, "Branch: \(branch)"]
        if !tickets.isEmpty {
            sections.append("Recent tickets, newest first: " + tickets.joined(separator: ", "))
        }
        var prLines = pullRequests.map { "- PR #\($0.number) (\($0.headRefName)) — \($0.title)" }
        var handoverLines = (whereTheCodeIs?.components(separatedBy: "\n") ?? [])
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }

        func assemble() -> String {
            var all = sections
            if !pullRequestsAvailable {
                all.append("Open pull requests: unavailable (GitHub connection or authentication could not be read).")
            } else if !prLines.isEmpty { all.append((["Open pull requests:"] + prLines).joined(separator: "\n")) }
            if !handoverLines.isEmpty {
                all.append((["Where the code is, from the last handover:"] + handoverLines)
                    .joined(separator: "\n"))
            }
            return all.joined(separator: "\n")
        }

        var block = assemble()
        while block.count > Self.maximumRenderedCharacters, !handoverLines.isEmpty {
            handoverLines.removeLast()
            block = assemble()
        }
        while block.count > Self.maximumRenderedCharacters, !prLines.isEmpty {
            prLines.removeLast()
            block = assemble()
        }
        // Should be unreachable; truncated rather than trusted.
        return block.count > Self.maximumRenderedCharacters
            ? String(block.prefix(Self.maximumRenderedCharacters)) : block
    }

    // MARK: - Reading the pieces

    /// `[A-Z]{2,5}-\d+` only, so lowercase branch names and dates do not match.
    public static func tickets(in subjects: [String]) -> [String] {
        guard let pattern = try? NSRegularExpression(pattern: "\\b[A-Z]{2,5}-\\d+\\b") else { return [] }
        var seen: Set<String> = []
        var out: [String] = []
        for subject in subjects {
            let range = NSRange(subject.startIndex..<subject.endIndex, in: subject)
            for match in pattern.matches(in: subject, range: range) {
                guard let found = Range(match.range, in: subject) else { continue }
                let id = String(subject[found])
                if seen.insert(id).inserted { out.append(id) }
            }
        }
        return out
    }

    /// A bare number is NOT a PR: it is more often a count, a duration or a line number.
    public static func pullRequestNumber(in text: String) -> Int? {
        let patterns = ["#(\\d+)", "\\bpulls?/(\\d+)\\b", "\\bPR\\s+(\\d+)\\b",
                        "\\bpull request\\s+(\\d+)\\b"]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let match = regex.firstMatch(in: text,
                                               range: NSRange(text.startIndex..<text.endIndex, in: text)),
                  let found = Range(match.range(at: 1), in: text)
            else { continue }
            return Int(text[found])
        }
        return nil
    }

    /// The PR it names, else the first ticket id, else `nil`. `nil` means nothing is looked up.
    public static func subject(in text: String) -> String? {
        if let number = pullRequestNumber(in: text) { return "#\(number)" }
        return tickets(in: [text]).first
    }

    /// Only names starting with a digit compete; undated names sort after every date. Names, not
    /// modification dates, since a checkout moves the date.
    public static func newestHandover(among names: [String]) -> String? {
        let handovers = names.filter { $0.hasPrefix("session-handover-") && $0.hasSuffix(".md") }
        let dated = handovers.filter { name in
            name.dropFirst("session-handover-".count).first.map(\.isNumber) ?? false
        }
        return dated.max() ?? handovers.max()
    }

    /// No such heading yields `nil` rather than the top of the file.
    public static func whereTheCodeIs(inHandover markdown: String, maximumLines: Int = 40) -> String? {
        let lines = markdown.components(separatedBy: "\n")
        guard let headingIndex = lines.firstIndex(where: { line in
            line.hasPrefix("#") && line.lowercased().contains("where the code is")
        }) else { return nil }

        var collected: [String] = []
        for line in lines[(headingIndex + 1)...] {
            if line.hasPrefix("#") { break }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" { continue }
            collected.append(line)
            if collected.count == maximumLines { break }
        }
        return collected.isEmpty ? nil : collected.joined(separator: "\n")
    }

    // MARK: - The read, and its ceiling

    public static let defaultTimeoutSeconds: TimeInterval = 2

    /// The timeout is total, not per command: `gh` without a network can hang. A `nil` from the
    /// reader is not a failure.
    public static func read(using reader: any CurrentStateReading,
                            timeoutSeconds: TimeInterval = defaultTimeoutSeconds,
                            trace: @escaping @Sendable (String) -> Void = { Trace.line($0) })
        async -> CurrentState? {
        enum Outcome: Sendable {
            case read(CurrentState?)
            case timedOut
        }
        return await withTaskGroup(of: Outcome.self, returning: CurrentState?.self) { group in
            group.addTask { .read(await reader.read()) }
            group.addTask {
                try? await sleepWithoutStalling(seconds: timeoutSeconds)
                return .timedOut
            }
            let first = await group.next()
            group.cancelAll()
            switch first {
            case let .read(state):
                return state
            default:
                trace("current state timed out after \(timeoutSeconds)s — no block")
                return nil
            }
        }
    }
}

/// A protocol so the shell calls can live in `CanvasMac`, which test targets cannot import.
public protocol CurrentStateReading: Sendable {
    /// Never throws: a block that could not be built is absent, not a failed conversation.
    func read() async -> CurrentState?
}
