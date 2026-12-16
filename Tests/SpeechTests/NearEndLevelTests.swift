import Testing
import Foundation
@testable import Perceive

// Step 1 — measure before building.
@Suite("NearEndLevelMeter")
struct NearEndLevelTests {

    @Test("dBFS of a known RMS")
    func decibelsOfKnownRMS() {
        #expect(abs(NearEndLevelMeter.decibels(rms: 1.0) - 0) < 0.01)
        #expect(abs(NearEndLevelMeter.decibels(rms: 0.1) - -20) < 0.01)
        #expect(abs(NearEndLevelMeter.decibels(rms: 0.01) - -40) < 0.01)
    }

    @Test("silence reports the floor, never -infinity")
    func silenceReportsFloor() {
        #expect(NearEndLevelMeter.decibels(rms: 0) == NearEndLevelMeter.silenceFloorDBFS)
        #expect(NearEndLevelMeter.decibels(rms: -1) == NearEndLevelMeter.silenceFloorDBFS)
    }

    @Test("RMS of a constant-amplitude block is that amplitude")
    func rmsOfBlock() {
        #expect(abs(NearEndLevelMeter.rms(of: [0.5, -0.5, 0.5, -0.5]) - 0.5) < 0.0001)
        #expect(NearEndLevelMeter.rms(of: []) == 0)
    }

    @Test("no summary until the window is full")
    func noSummaryUntilWindowFull() {
        var meter = NearEndLevelMeter(window: 10)
        for _ in 0..<9 {
            #expect(meter.observe(rms: 0.1, partial: "", isReplyPlaying: true) == nil)
        }
        #expect(meter.observe(rms: 0.1, partial: "", isReplyPlaying: true) != nil)
    }

    @Test("the summary carries the level spread and the partial's emptiness")
    func summaryCarriesLevelsAndPartials() throws {
        var meter = NearEndLevelMeter(window: 4)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)     // -20
        _ = meter.observe(rms: 0.01, partial: "", isReplyPlaying: true)    // -40
        _ = meter.observe(rms: 0.1, partial: "  ", isReplyPlaying: true)   // whitespace is empty
        let last = meter.observe(rms: 1.0, partial: "no stop", isReplyPlaying: true)
        let summary = try #require(last)

        #expect(summary.chunks == 4)
        #expect(abs(summary.peakDBFS - 0) < 0.01)
        #expect(abs(summary.floorDBFS - -40) < 0.01)
        #expect(summary.emptyPartials == 3)
        #expect(summary.textPartials == 1)
        #expect(summary.speakingChunks == 4)
    }

    @Test("chunks are attributed to whether a reply was playing")
    func speakingChunksCounted() throws {
        var meter = NearEndLevelMeter(window: 4)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: false)
        let last = meter.observe(rms: 0.1, partial: "", isReplyPlaying: false)
        let summary = try #require(last)
        #expect(summary.speakingChunks == 2)
    }

    @Test("the window restarts after each summary")
    func windowRestarts() throws {
        var meter = NearEndLevelMeter(window: 2)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        let second = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        let first = try #require(second)
        #expect(first.chunks == 2)
        #expect(meter.observe(rms: 0.1, partial: "", isReplyPlaying: true) == nil)
    }

    @Test("reset drops a half-built window")
    func resetDropsPartialWindow() {
        var meter = NearEndLevelMeter(window: 2)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        meter.reset()
        #expect(meter.observe(rms: 0.1, partial: "", isReplyPlaying: true) == nil,
                "the dropped chunk must not count toward the next window")
    }

    @Test("the trace line names the numbers a reader needs")
    func traceLineIsReadable() throws {
        var meter = NearEndLevelMeter(window: 2)
        _ = meter.observe(rms: 0.1, partial: "", isReplyPlaying: true)
        let last = meter.observe(rms: 0.1, partial: "yes", isReplyPlaying: true)
        let summary = try #require(last)
        let line = summary.line
        #expect(line.contains("nearEnd"))
        #expect(line.contains("chunks=2"))
        #expect(line.contains("speaking=2"))
        #expect(line.contains("partials=1/2"))
        #expect(line.contains("dBFS"))
    }
}
