import Foundation
import Base

/// Driven by the player under its own lock; the player emits returned reports after unlocking, since a report runs a closure.
public struct UtteranceLedger: Sendable, Equatable {
    private struct Entry: Sendable, Equatable {
        let tag: UtteranceTag
        var generated = 0
        var played = 0
        var chunksStarted = 0
        var chunkCount = 0
        var closed = false
        var reported = false

        var isDone: Bool { closed && played >= generated }

        func report(_ outcome: UtterancePlayback.Outcome) -> UtterancePlayback {
            UtterancePlayback(tag: tag, outcome: outcome,
                              framesGenerated: generated, framesPlayed: played,
                              chunksStarted: chunksStarted, chunkCount: chunkCount)
        }
    }

    private var entries: [Entry] = []
    /// For the first-frame rule when FluidAudio's own index is absent.
    private var current: Int?

    public init() {}

    public var outstanding: Int { entries.filter { !$0.reported }.count }

    /// Ordinal is enqueue order, which is what FluidAudio's `utteranceIndex` counts.
    public mutating func enqueued(_ tag: UtteranceTag) {
        entries.append(Entry(tag: tag))
    }

    /// Without `utteranceIndex`, a text's first frame is `chunkIndex == 0 && frameIndex == 0`, yielded once per text.
    public mutating func generated(utteranceIndex: Int?, chunkIndex: Int, chunkCount: Int,
                                   frameIndex: Int) -> (ordinal: Int?, completed: [UtterancePlayback]) {
        let ordinal: Int
        if let utteranceIndex {
            ordinal = utteranceIndex
        } else if chunkIndex == 0, frameIndex == 0 {
            ordinal = current.map { $0 + 1 } ?? 0
        } else if let current {
            ordinal = current
        } else {
            return (nil, [])
        }
        guard entries.indices.contains(ordinal) else { return (nil, []) }
        current = ordinal

        // Frames arrive in enqueue order, so every earlier text has all the frames it will get.
        var completed: [UtterancePlayback] = []
        for earlier in 0..<ordinal where !entries[earlier].closed {
            entries[earlier].closed = true
            if let report = takeIfDone(earlier) { completed.append(report) }
        }

        entries[ordinal].generated += 1
        entries[ordinal].chunkCount = max(entries[ordinal].chunkCount, chunkCount)
        entries[ordinal].chunksStarted = max(entries[ordinal].chunksStarted, chunkIndex + 1)
        return (ordinal, completed)
    }

    public mutating func played(ordinal: Int) -> UtterancePlayback? {
        playedFrame(ordinal: ordinal).report
    }

    /// `started` is set exactly when that text's played count goes from 0 to 1.
    public mutating func playedFrame(ordinal: Int) -> (started: UtteranceTag?, report: UtterancePlayback?) {
        guard entries.indices.contains(ordinal) else { return (nil, nil) }
        entries[ordinal].played += 1
        let started = entries[ordinal].played == 1 ? entries[ordinal].tag : nil
        return (started, takeIfDone(ordinal))
    }

    public mutating func streamFinished() -> [UtterancePlayback] {
        var completed: [UtterancePlayback] = []
        for ordinal in entries.indices where !entries[ordinal].closed {
            entries[ordinal].closed = true
            if let report = takeIfDone(ordinal) { completed.append(report) }
        }
        return completed
    }

    /// Includes texts that never generated a frame.
    public mutating func cancelled() -> [UtterancePlayback] {
        var cut: [UtterancePlayback] = []
        for ordinal in entries.indices where !entries[ordinal].reported {
            entries[ordinal].closed = true
            entries[ordinal].reported = true
            cut.append(entries[ordinal].report(.cut))
        }
        return cut
    }

    private mutating func takeIfDone(_ ordinal: Int) -> UtterancePlayback? {
        guard !entries[ordinal].reported, entries[ordinal].isDone else { return nil }
        entries[ordinal].reported = true
        // A text with no frames was never audible; "complete" would start a confirmation's clock
        // for an unheard question.
        return entries[ordinal].report(entries[ordinal].generated > 0 ? .complete : .cut)
    }
}

/// For start/stop-callback devices (the system synthesizer). Gaps do not count. Callers serialize access.
public struct AudiblePlaybackDuration: Sendable {
    private var accumulated = 0.0
    private var startedAt: Double?
    public init() {}
    public mutating func start(at time: Double) {
        guard startedAt == nil else { return }
        startedAt = time
    }
    public mutating func stop(at time: Double) {
        accumulated = seconds(at: time)
        startedAt = nil
    }
    public func seconds(at time: Double) -> Double {
        accumulated + (startedAt.map { max(0, time - $0) } ?? 0)
    }
}
