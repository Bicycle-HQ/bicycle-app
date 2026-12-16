import Foundation
import Testing
import TestSupport

/// Logged sessions replayed through the shipped perception chain; the caption and chat must follow the rules.
@Suite("Perception replay", .serialized)
struct PerceptionReplayTests {
    static let folder = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("scripts/replay-perception/cases")

    static var caseNames: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".json") }.sorted()
    }

    static func load(_ name: String) throws -> PerceptionCase {
        try PerceptionCase(contentsOf: folder.appendingPathComponent(name))
    }

    static let pauseCase = "743148D9-pause-then-more.json"

    /// Fails on a broken rule, and on a missing answer when the timing is the recorded one; a rule the case lists as known is a known issue.
    /// Moved timing asks Jev about other words, so there a missing answer is printed, not failed.
    static func expectRules(_ replay: PerceptionCase, _ result: PerceptionReplayResult, label: String,
                            recordedTiming: Bool = true) {
        for missing in result.missingAnswers {
            if recordedTiming { Issue.record("\(label): \(missing)") } else { print("\(label): \(missing)") }
        }
        let violations = PerceptionRules.check(result)
        for violation in violations {
            if replay.knownIssues.contains(violation.rule) {
                withKnownIssue { Issue.record("\(label): \(violation)") }
            } else {
                Issue.record("\(label): \(violation)")
            }
        }
    }

    @Test("each case's caption and chat follow the rules", arguments: caseNames)
    func replayCase(_ name: String) async throws {
        let replay = try Self.load(name)
        let result = try await PerceptionReplay.play(replay)
        print(result.snapshots.filter { $0.input != nil }.map { "\(name) \($0)" }.joined(separator: "\n"))
        Self.expectRules(replay, result, label: name)
    }

    @Test("the pause case follows the rules with Jev and the voice at a tenth, once and ten times their delays",
          arguments: [0.1, 1, 10])
    func delaySweep(_ scale: Double) async throws {
        let replay = try Self.load(Self.pauseCase)
        let result = try await PerceptionReplay.play(replay, scale: scale)
        Self.expectRules(replay, result, label: "scale \(scale)", recordedTiming: scale == 1)
    }

    @Test("the pause case follows the rules at five jitter seeds, and one seed gives the same snapshots twice")
    func jitter() async throws {
        let replay = try Self.load(Self.pauseCase)
        for seed in UInt64(1)...5 {
            let result = try await PerceptionReplay.play(replay, jitter: (seed, 300))
            Self.expectRules(replay, result, label: "seed \(seed)", recordedTiming: false)
        }
        let first = try await PerceptionReplay.play(replay, jitter: (3, 300))
        let second = try await PerceptionReplay.play(replay, jitter: (3, 300))
        #expect(first.snapshots == second.snapshots)
    }
}
