import Foundation

/// What git shows a run changed and the test commands seen. The voice explains a run from this, not the agent's words.
public struct RunMeasurement: Sendable, Equatable, Codable {
    /// Path relative to the repository root.
    public struct File: Sendable, Equatable, Codable {
        public var path: String
        /// `nil` for a binary file.
        public var added: Int?
        public var removed: Int?

        public init(path: String, added: Int?, removed: Int?) {
            self.path = path
            self.added = added
            self.removed = removed
        }
    }

    public var place: String
    /// Whether git could tell the run's changes from what was there before.
    public var known: Bool
    public var files: [File]
    public var commits: Int
    /// In order, at most a few.
    public var tests: [String]
    /// Ended with the agent's final report.
    public var reported: Bool
    /// e.g. "it went quiet for 300 seconds".
    public var endedWithout: String?

    public init(place: String, known: Bool, files: [File], commits: Int, tests: [String],
                reported: Bool, endedWithout: String? = nil) {
        self.place = place
        self.known = known
        self.files = files
        self.commits = commits
        self.tests = tests
        self.reported = reported
        self.endedWithout = endedWithout
    }

    public static let maxTests = 4

    /// From activity lines ("Running: …").
    public static func testCommands(in activity: [String]) -> [String] {
        var seen = Set<String>()
        return activity.compactMap { line -> String? in
            let command: String
            if line.hasPrefix(testPrefix) {
                command = String(line.dropFirst(testPrefix.count))
            } else if line.hasPrefix("Running: ") {
                command = String(line.dropFirst("Running: ".count))
            } else {
                return nil
            }
            guard isTestCommand(command), seen.insert(command).inserted else { return nil }
            return command
        }.suffix(maxTests).map { $0 }
    }

    /// The feed line a runner writes with a test command in full.
    public static let testPrefix = "Test command: "

    public static func isTestCommand(_ command: String) -> Bool {
        let words = ["pytest", "unittest", "tox", "swift test", "npm test", "yarn test", "pnpm test", "go test",
                     "cargo test", "jest", "vitest", "rspec", "mvn test", "gradle test", "make test", "check_"]
        let lowered = command.lowercased()
        return words.contains(where: lowered.contains)
    }

    /// What the voice reads: what changed, where, and what was run.
    public var summary: String {
        var lines: [String] = []
        let where_ = place
        if !known {
            lines.append("Git could not measure what the run changed in \(where_).")
        } else if files.isEmpty && commits == 0 {
            lines.append("Git shows that the run changed no file in \(where_).")
        } else {
            let listed = files.prefix(12).map { file -> String in
                guard let added = file.added, let removed = file.removed else { return "\(file.path) (binary)" }
                return "\(file.path) (+\(added) −\(removed))"
            }
            let more = files.count > 12 ? ", and \(files.count - 12) more" : ""
            lines.append("Git shows that the run changed \(files.count) file\(files.count == 1 ? "" : "s") in \(where_): "
                         + listed.joined(separator: ", ") + more + "."
                         + (commits > 0 ? " It made \(commits) commit\(commits == 1 ? "" : "s")." : " Nothing is committed."))
        }
        if !tests.isEmpty {
            lines.append("Test commands it ran: " + tests.map { "`\($0)`" }.joined(separator: "; ") + ".")
        }
        if !reported {
            lines.append("The run ended without a final report" + (endedWithout.map { " (\($0))" } ?? "") + ".")
        }
        return lines.joined(separator: " ")
    }

    public var traceFields: String {
        let added = files.compactMap(\.added).reduce(0, +)
        let removed = files.compactMap(\.removed).reduce(0, +)
        return "known=\(known) files=\(files.count) +\(added) -\(removed)"
            + " commits=\(commits) tests=\(tests.count) reported=\(reported)"
    }
}
