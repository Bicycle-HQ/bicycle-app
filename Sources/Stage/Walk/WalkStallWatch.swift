import Foundation
import Base

/// Traces once when a walk has not moved for longer than its step should take. `system_slept` when
/// the uptime clock saw less than the wall clock.
public final class WalkStallWatch: @unchecked Sendable {
    /// Added to every phase's expected length before it counts as a stall.
    public static let slackSeconds: TimeInterval = 20
    static let checkEvery: Duration = .seconds(5)

    private struct State {
        var walk: String
        var step: Int
        var total: Int
        var phase: String
        var wall: Date
        var uptime: UInt64
        var budget: TimeInterval
        var reported = false
    }

    private let lock = Lock()
    private var state: State?
    private var task: Task<Void, Never>?
    private let trace: @Sendable (String) -> Void

    public init(trace: @escaping @Sendable (String) -> Void = { Trace.line($0) }) {
        self.trace = trace
    }

    deinit { task?.cancel() }

    /// `step` is 0-based; `expected` is seconds (0 for an instant phase).
    public func advance(walk: String, step: Int, total: Int, phase: String, expected: TimeInterval = 0) {
        let now = Date()
        let uptime = uptimeNanoseconds()
        let over: (State, TimeInterval)? = lock.withLock {
            let previous = state
            state = State(walk: walk, step: step, total: total, phase: phase, wall: now, uptime: uptime,
                          budget: Self.slackSeconds + max(0, expected))
            if task == nil {
                task = Task { [weak self] in
                    while !Task.isCancelled {
                        try? await sleepWithoutStalling(for: Self.checkEvery)
                        guard let self, self.check() else { return }
                    }
                }
            }
            guard let previous, previous.reported else { return nil }
            return (previous, now.timeIntervalSince(previous.wall))
        }
        if let (previous, after) = over {
            trace("walk stall over walk=\(previous.walk) step=\(previous.step + 1) after_s=\(Int(after.rounded())) "
                  + "now_step=\(step + 1) phase=\(phase)")
        }
    }

    public func end() {
        lock.withLock {
            state = nil
            task?.cancel()
            task = nil
        }
    }

    private func check() -> Bool {
        let now = Date()
        let line: String? = lock.withLock {
            guard var current = state else { task = nil; return nil }
            let waited = now.timeIntervalSince(current.wall)
            guard !current.reported, waited > current.budget else { return nil }
            current.reported = true
            state = current
            let up = Double(uptimeNanoseconds() &- current.uptime) / 1_000_000_000
            let slept = waited - up
            let reason = slept > 5 ? "system_slept slept_s=\(Int(slept.rounded()))" : Self.reason(current.phase)
            return "walk stalled walk=\(current.walk) step=\(current.step + 1) of=\(current.total) "
                + "for_s=\(Int(waited.rounded())) budget_s=\(Int(current.budget.rounded())) "
                + "phase=\(current.phase) reason=\(reason)"
        }
        if let line { trace(line) }
        return lock.withLock { state != nil }
    }

    static func reason(_ phase: String) -> String {
        switch phase {
        case "start_line_waiting", "narration_waiting":
            return "narration_not_started (waiting for the floor or for speech synthesis)"
        case "start_line_playing", "narration_playing":
            return "narration_still_playing (longer than its text at the speaking rate)"
        case "applying":
            return "step_not_applied_yet (the board has not answered the step's patch)"
        case "frame":
            return "frame_not_heard (its caption has not finished: waiting for the floor, speech, or playback)"
        default:
            return "unknown"
        }
    }
}
