import Base
import Runtime
import KnowledgeBase
import Foundation
import Observation

/// Live feed of a dispatched brief, read from the session's transcript since Canvas does not own its stdout.
/// Shows what the session does while the brief is outstanding, not only what the brief caused.
@MainActor
@Observable
public final class DispatchActivityMonitor {

    /// Drops the oldest lines; same cap as `LookupCoordinator.maxActivityLines`.
    public static let maxActivityLines = 200

    public static let pollInterval: TimeInterval = 1

    /// Covers the ~20 s gap before the outcome card exists, so a finished run does not look lost.
    public static let finishedRetention: TimeInterval = 5 * 60

    public struct FinishedRun: Identifiable, Sendable, Equatable {
        public var id: String { token }
        public let token: String
        public let sessionID: String
        public let brief: String
        public let finishedAt: Date
    }

    private struct Watch {
        let sessionID: String
        let tail: TranscriptTail
        let brief: String
        var lines: [String] = []
        var finishedAt: Date?
    }

    /// Keyed by token: two briefs to one session have different feeds.
    private var watches: [String: Watch] = [:]

    /// Same shape as `LookupCoordinator.trace`, so `CANVAS_TRACE=1` shows both lanes.
    @ObservationIgnored public var trace: ((String) -> Void)?

    @ObservationIgnored private var timer: Timer?

    public init() {}

    // MARK: - Opening and closing a feed

    /// Idempotent per token.
    public func start(token: String, sessionID: String, transcriptPath: String, offset: UInt64,
                      brief: String = "") {
        guard !token.isEmpty, !transcriptPath.isEmpty, watches[token] == nil else { return }
        watches[token] = Watch(sessionID: sessionID,
                               tail: TranscriptTail(path: transcriptPath, startOffset: offset),
                               brief: brief)
        startTimerIfNeeded()
    }

    /// Stops reading at once, or the session's next turn is attributed to this row.
    /// A finished token keeps its first `finishedAt`; four paths can close a dispatch.
    public func stop(token: String, at: Date = Date()) {
        guard var watch = watches[token], watch.finishedAt == nil else { return }
        watch.finishedAt = at
        watches[token] = watch
        // The timer keeps running while rows are retained; it sweeps them.
        stopTimerIfIdle()
    }

    public func isFinished(token: String) -> Bool { watches[token]?.finishedAt != nil }

    public func finishedRuns(inSession sessionID: String) -> [FinishedRun] {
        watches
            .compactMap { token, watch -> FinishedRun? in
                guard watch.sessionID == sessionID, let finishedAt = watch.finishedAt else { return nil }
                return FinishedRun(token: token, sessionID: sessionID,
                                   brief: watch.brief, finishedAt: finishedAt)
            }
            .sorted { $0.finishedAt < $1.finishedAt }
    }

    /// For lines not in the transcript, such as permission decisions. No-op once the feed is closed.
    public func note(token: String, line: String) {
        guard var watch = watches[token], !line.isEmpty else { return }
        watch.lines.append(line)
        if watch.lines.count > Self.maxActivityLines {
            watch.lines.removeFirst(watch.lines.count - Self.maxActivityLines)
        }
        watches[token] = watch
        trace?("dispatch activity token=\(token) \(line)")
    }

    /// Live feeds only; finished ones are `finishedRuns(inSession:)`.
    public func tokens(inSession sessionID: String) -> [String] {
        watches.filter { $0.value.sessionID == sessionID && $0.value.finishedAt == nil }.keys.sorted()
    }

    // MARK: - Reading a feed

    public func activity(for token: String) -> [String] {
        watches[token]?.lines ?? []
    }

    public func latest(for token: String) -> String? {
        watches[token]?.lines.last
    }

    public var watchedCount: Int { watches.count }

    public func isMonitoring(token: String) -> Bool {
        guard let watch = watches[token] else { return false }
        return watch.finishedAt == nil
    }

    // MARK: - Polling

    private func startTimerIfNeeded() {
        guard timer == nil, !watches.isEmpty else { return }
        // `.common` mode keeps it ticking during menu or scroll tracking.
        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stopTimerIfIdle() {
        guard watches.isEmpty else { return }
        timer?.invalidate()
        timer = nil
    }

    /// Public so tests can drive it without waiting.
    public func poll(now: Date = Date()) {
        sweepFinished(now: now)
        for token in watches.keys.sorted() {
            guard var watch = watches[token], watch.finishedAt == nil else { continue }
            let lines = watch.tail.poll()
            guard !lines.isEmpty else { continue }

            for line in lines {
                guard let sentence = LookupActivity.describe(claudeLine: line) else { continue }
                watch.lines.append(sentence)
                trace?("dispatch activity token=\(token) \(sentence)")
            }
            if watch.lines.count > Self.maxActivityLines {
                watch.lines.removeFirst(watch.lines.count - Self.maxActivityLines)
            }
            watches[token] = watch
        }
    }

    /// Swept from the poll; a timer per closed dispatch would leak.
    private func sweepFinished(now: Date) {
        let expired = watches.filter { _, watch in
            guard let finishedAt = watch.finishedAt else { return false }
            return now.timeIntervalSince(finishedAt) > Self.finishedRetention
        }
        guard !expired.isEmpty else { return }
        for token in expired.keys { watches[token] = nil }
        stopTimerIfIdle()
    }

    // MARK: - Where a transcript lives

    /// Claude Code's rule: `~/.claude/projects/<cwd with "/" → "-">/<session-id>.jsonl`.
    /// Mirrors `SessionManager.transcriptPath(for:)`. `nonisolated` for background callers.
    public nonisolated static func transcriptPath(sessionID: String, cwd: String) -> String? {
        guard !sessionID.isEmpty, !cwd.isEmpty else { return nil }
        let slug = cwd.replacingOccurrences(of: "/", with: "-")
        return NSHomeDirectory() + "/.claude/projects/" + slug + "/" + sessionID + ".jsonl"
    }
}
