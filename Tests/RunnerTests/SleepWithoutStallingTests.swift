import Foundation
import Testing
import Base

/// `sleepWithoutStalling`: a long sleep pending must not hold shorter ones. Under wasmtime (symlinked into
/// PortableTests) Swift 6.4.2's cooperative executor parks a short timer behind a pending long one; slicing
/// bounds that.
struct SleepWithoutStallingTests {
    static func twentyTicks() async -> Duration {
        let start = ContinuousClock.now
        for _ in 0..<20 { try? await Task.sleep(for: .milliseconds(1)) }
        return ContinuousClock.now - start
    }

    @Test("two long sliced sleeps pending: twenty 1 ms sleeps still take well under a second")
    func shortSleepsRunBesideLongOnes() async {
        let a = Task { try? await sleepWithoutStalling(for: .seconds(3)) }
        let b = Task { try? await sleepWithoutStalling(for: .seconds(4)) }
        await Task.yield()
        let took = await Self.twentyTicks()
        a.cancel(); b.cancel()
        _ = await a.value; _ = await b.value
        #expect(took < .seconds(1), "twenty 1 ms sleeps took \(took)")
    }

    @Test("a sliced sleep sleeps its whole duration and ends early when cancelled")
    func durationAndCancel() async {
        let start = ContinuousClock.now
        try? await sleepWithoutStalling(for: .milliseconds(60))
        #expect(ContinuousClock.now - start >= .milliseconds(60))
        let long = Task { () -> Bool in
            do { try await sleepWithoutStalling(for: .seconds(30)); return false } catch { return true }
        }
        try? await Task.sleep(for: .milliseconds(5))
        let cancelledAt = ContinuousClock.now
        long.cancel()
        #expect(await long.value, "a cancelled sleep throws")
        #expect(ContinuousClock.now - cancelledAt < .seconds(2))
    }
}
