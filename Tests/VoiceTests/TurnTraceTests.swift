import Foundation
import Testing
@testable import Runtime

/// TC6: per-stage latency, against an injected clock so nothing here sleeps.
struct TurnTraceTests {

    /// Hands out `times` in order, one per call — deterministic stand-in for `{ Date.timeIntervalSince1970
    /// }`. `TurnTrace` requires a `@Sendable` clock closure, so this needs to be genuinely thread-safe too,
    /// not just single-threaded in practice — an `NSLock`, the same pattern `TurnTrace` itself uses.
    final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private let times: [TimeInterval]
        private var index = 0
        init(times: [TimeInterval]) { self.times = times }
        func next() -> TimeInterval {
            lock.lock(); defer { lock.unlock() }
            defer { index += 1 }
            return times[index]
        }
    }

    @Test("stages are reported as deltas from end-of-utterance, in order")
    func traceReportsDeltas() {
        let clock = FakeClock(times: [10.0, 10.25, 10.9, 11.05])
        let trace = TurnTrace(clock: clock.next)

        trace.mark(.endOfUtterance)   // t=10.00
        trace.mark(.transcriptFinal)  // t=10.25  → +250ms
        trace.mark(.modelFirstToken)  // t=10.90  → +900ms
        trace.mark(.firstAudio)       // t=11.05  → +1050ms

        #expect(trace.summary ==
            "eou→asr 250ms · eou→ttft 900ms · eou→audio 1050ms")
    }

    @Test("a stage that never fired is named rather than silently omitted")
    func traceNamesMissingStages() {
        let clock = FakeClock(times: [10.0, 10.25])
        let trace = TurnTrace(clock: clock.next)
        trace.mark(.endOfUtterance)
        trace.mark(.transcriptFinal)

        // A turn that failed before the model answered must SAY so.
        #expect(trace.summary == "eou→asr 250ms · eou→ttft — · eou→audio —")
    }

    @Test("a stage marked twice keeps the FIRST stamp, so a caller double-fire cannot hide")
    func firstWriteWins() {
        let clock = FakeClock(times: [10.0, 10.5, 11.2])
        let trace = TurnTrace(clock: clock.next)

        trace.mark(.endOfUtterance)   // t=10.0
        trace.mark(.transcriptFinal)  // t=10.5 → +500ms
        trace.mark(.transcriptFinal)  // t=11.2 — a double-fire; must be IGNORED

        // If `mark` overwrote, this would read 1200ms and look like a slow ASR rather than a bug in the caller.
        #expect(trace.summary == "eou→asr 500ms · eou→ttft — · eou→audio —")
    }
}
