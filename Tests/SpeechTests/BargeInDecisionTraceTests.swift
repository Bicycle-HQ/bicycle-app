import Testing
import Foundation
@testable import Perceive
import Base

// The log could not show that: nothing said which route a partial took, what the voice-activity lock read, or
// how old the words were.
@Suite("BargeInDecisionTrace")
struct BargeInDecisionTraceTests {

    private func decision(
        _ text: String, route: BargeInDecision.Route = .armed,
        outcome: BargeInDecision.Outcome = .noVoice, recency: Int = 0
    ) -> BargeInDecision {
        BargeInDecision(route: route, outcome: outcome, armed: true, armedBySpeechQueue: false,
                        voiceRecency: recency, pending: false, playing: true, text: text)
    }

    @Test("a repeated identical decision is written once")
    func repeatsAreDeduplicated() {
        var trace = BargeInDecisionTrace()
        #expect(trace.line(for: decision("Yes."), now: 10) != nil)
        #expect(trace.line(for: decision("Yes."), now: 10.2) == nil)
    }

    @Test("the same words reaching a different outcome are written, with their age")
    func outcomeChangeShowsTextAge() throws {
        var trace = BargeInDecisionTrace()
        _ = trace.line(for: decision("Yes."), now: 11.182)
        let written = trace.line(for: decision("Yes.", outcome: .fired, recency: 2), now: 12.466)
        let fired = try #require(written)
        #expect(fired.contains("outcome=fired"))
        #expect(fired.contains("recency=2"))
        #expect(fired.contains("textAge=1284ms"))
        #expect(fired.contains("partial=\"Yes.\""))
    }

    @Test("new words restart the age")
    func newTextRestartsAge() throws {
        var trace = BargeInDecisionTrace()
        _ = trace.line(for: decision("Hi,"), now: 2.0)
        let written = trace.line(for: decision("Hi. I'm"), now: 2.8)
        let line = try #require(written)
        #expect(line.contains("textAge=0ms"))
    }

    @Test("the decision's age is known without tracing")
    func ageWithoutLine() {
        var trace = BargeInDecisionTrace()
        _ = trace.line(for: decision("Yes."), now: 11.182)
        #expect(trace.textAgeMilliseconds(now: 12.466) == 1284)
    }

    @Test("product properties carry the decision but never the words")
    func productPropertiesOmitText() {
        let fired = BargeInDecision(route: .armed, outcome: .fired, armed: true, armedBySpeechQueue: true,
                                    voiceRecency: 2, pending: false, playing: true, text: "Hi. I'm")
        let properties = fired.productProperties(textAgeMs: 800)
        #expect(properties["barge_in_route"] == .string("armed"))
        #expect(properties["barge_in_text_age_ms"] == .int(800))
        #expect(properties["barge_in_voice_recency"] == .int(2))
        #expect(properties["barge_in_armed_by_queue"] == .bool(true))
        #expect(properties["barge_in_pending"] == .bool(false))
        #expect(properties["barge_in_playing"] == .bool(true))
        #expect(properties["barge_in_word_count"] == .int(2))
        #expect(properties["barge_in_control_word"] == .bool(false))
        #expect(!properties.values.contains(.string("Hi. I'm")))
    }

    @Test("a lone control word is flagged")
    func controlWordFlagged() {
        let yes = BargeInDecision(route: .pending, outcome: .fired, armed: false, armedBySpeechQueue: false,
                                  voiceRecency: 0, pending: true, playing: false, text: "Yes.")
        let properties = yes.productProperties(textAgeMs: 0)
        #expect(properties["barge_in_word_count"] == .int(1))
        #expect(properties["barge_in_control_word"] == .bool(true))
    }

    @Test("empty partials are not written")
    func emptyPartialsAreSilent() {
        var trace = BargeInDecisionTrace()
        #expect(trace.line(for: decision("  "), now: 1) == nil)
    }
}

@Suite("FarEndLevelMeter")
struct FarEndLevelMeterTests {

    @Test("one summary per window of rendered audio")
    func summarisesPerWindow() throws {
        var meter = FarEndLevelMeter(windowSeconds: 1)
        #expect(meter.observe(rms: 0.1, frames: 12_000, sampleRate: 24_000) == nil)
        let written = meter.observe(rms: 0.01, frames: 12_000, sampleRate: 24_000)
        let line = try #require(written)
        #expect(line.contains("farEnd"))
        #expect(line.contains("seconds=1.00"))
        #expect(line.contains("mean=-30.0"))
        #expect(line.contains("peak=-20.0"))
    }

    @Test("flush reports a partial window once, then nothing")
    func flushReportsRemainder() {
        var meter = FarEndLevelMeter(windowSeconds: 1)
        _ = meter.observe(rms: 0.1, frames: 2_400, sampleRate: 24_000)
        #expect(meter.flush()?.contains("seconds=0.10") == true)
        #expect(meter.flush() == nil)
    }
}
