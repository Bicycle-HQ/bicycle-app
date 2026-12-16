import Foundation
import Testing
@testable import TelemetryKit

/// Threshold crossings and growth rate of the footprint watch.
struct MemoryWatchTests {

    static let mb: UInt64 = 1_048_576
    static let start = Date(timeIntervalSince1970: 0)

    @Test func belowTheFirstThresholdSaysNothing() {
        var watch = MemoryWatch(thresholdsMB: [1024, 2048])
        #expect(watch.observe(footprintBytes: 500 * Self.mb, at: Self.start) == nil)
    }

    @Test func eachThresholdFiresOnce() {
        var watch = MemoryWatch(thresholdsMB: [1024, 2048])
        #expect(watch.observe(footprintBytes: 1100 * Self.mb, at: Self.start)?.thresholdMB == 1024)
        #expect(watch.observe(footprintBytes: 1200 * Self.mb, at: Self.start + 10) == nil)
        #expect(watch.observe(footprintBytes: 900 * Self.mb, at: Self.start + 20) == nil)
        #expect(watch.observe(footprintBytes: 1100 * Self.mb, at: Self.start + 30) == nil)
        #expect(watch.observe(footprintBytes: 2048 * Self.mb, at: Self.start + 40)?.thresholdMB == 2048)
    }

    @Test func aJumpPastSeveralReportsOnlyTheHighest() {
        var watch = MemoryWatch(thresholdsMB: [1024, 2048, 4096])
        let crossing = watch.observe(footprintBytes: 5000 * Self.mb, at: Self.start)
        #expect(crossing == .init(thresholdMB: 4096, footprintMB: 5000, growthMBPerMinute: nil))
    }

    @Test func growthIsPerMinuteOverThePreviousSample() {
        var watch = MemoryWatch(thresholdsMB: [1024])
        _ = watch.observe(footprintBytes: 600 * Self.mb, at: Self.start)
        let crossing = watch.observe(footprintBytes: 1050 * Self.mb, at: Self.start + 10)
        #expect(crossing?.growthMBPerMinute == 2700)
    }

    @Test func footprintIsReadable() {
        #expect((MemoryFootprint.current() ?? 0) > 0)
    }
}
