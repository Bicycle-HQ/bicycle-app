import Foundation
import Synchronization
import Testing
import Base
import Runtime

// The `Trace` port (VOI-232) replaces the static `trace` on `SessionManager`. The bytes it
// writes are parsed by `scripts/turn-timing.py` and read in hand-run logs, so
// the line format is pinned here, and so is the promise that a disabled trace
// costs nothing: the message is not even built.
//
// `Trace` is process-wide state. The suite is serialized so the two tests
// that install a tracer never overlap, and each test filters what it captured
// by its own message, because other suites in this process may trace while a
// capturing tracer is installed. Each test puts the shipping sink back.

/// Collects every line it is given.
private final class CapturingTracer: Tracer {
    let isEnabled: Bool
    private let captured = Mutex<[String]>([])

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    func write(_ line: String) { captured.withLock { $0.append(line) } }

    var lines: [String] { captured.withLock { $0 } }
}

/// Collects every line with the channel it came on, as telemetry's debug log
/// will.
private final class ChannelTracer: Tracer {
    let isEnabled: Bool
    private let captured = Mutex<[(String, TraceChannel)]>([])

    init(isEnabled: Bool) { self.isEnabled = isEnabled }

    func write(_ line: String) { write(line, channel: .canvas) }
    func write(_ line: String, channel: TraceChannel) { captured.withLock { $0.append((line, channel)) } }

    func lines(containing marker: String) -> [String] {
        captured.withLock { $0.filter { $0.0.contains(marker) }.map(\.0) }
    }
    func channels(containing marker: String) -> [TraceChannel] {
        captured.withLock { $0.filter { $0.0.contains(marker) }.map(\.1) }
    }
}

@Suite(.serialized)
struct TraceTests {
    @Test func disabledTraceDoesNotBuildTheMessage() {
        Trace.install(CapturingTracer(isEnabled: false))
        defer { Trace.install(StderrTracer()) }

        let evaluations = Mutex(0)
        func message() -> String {
            evaluations.withLock { $0 += 1 }
            return "trace-tests-disabled"
        }
        Trace.line(message())

        #expect(Trace.isEnabled == false)
        #expect(evaluations.withLock { $0 } == 0)
    }

    @Test func enabledTraceWritesTheCanvasLine() {
        let tracer = CapturingTracer(isEnabled: true)
        Trace.install(tracer)
        defer { Trace.install(StderrTracer()) }

        Trace.line("hello")

        #expect(Trace.isEnabled == true)
        #expect(tracer.lines.filter { $0.contains("hello") } == ["[canvas] hello\n"])
    }

    @Test func stderrTracerIsOnOnlyForCanvasTraceOne() {
        #expect(StderrTracer(environment: ["CANVAS_TRACE": "1"]).isEnabled == true)
        #expect(StderrTracer(environment: ["CANVAS_TRACE": "0"]).isEnabled == false)
        #expect(StderrTracer(environment: [:]).isEnabled == false)
    }

    // MARK: - Attached tracers (telemetry)

    @Test func attachedTracerReceivesCanvasLinesBesideTheInstalledOne() {
        let installed = CapturingTracer(isEnabled: true)
        Trace.install(installed)
        let attached = ChannelTracer(isEnabled: true)
        let attachment = Trace.add(attached)
        defer { Trace.remove(attachment); Trace.install(StderrTracer()) }

        Trace.line("trace-tests-both")

        #expect(installed.lines.filter { $0.contains("trace-tests-both") } == ["[canvas] trace-tests-both\n"])
        #expect(attached.lines(containing: "trace-tests-both") == ["[canvas] trace-tests-both\n"])
        #expect(attached.channels(containing: "trace-tests-both") == [.canvas])
    }

    @Test func attachedTracerAloneEnablesTheTrace() {
        Trace.install(CapturingTracer(isEnabled: false))
        let attached = ChannelTracer(isEnabled: true)
        let attachment = Trace.add(attached)
        defer { Trace.install(StderrTracer()) }

        #expect(Trace.isEnabled == true)
        Trace.line("trace-tests-attached-only")
        #expect(attached.lines(containing: "trace-tests-attached-only") == ["[canvas] trace-tests-attached-only\n"])

        Trace.remove(attachment)
        #expect(Trace.isEnabled == false)
        Trace.line("trace-tests-after-remove")
        #expect(attached.lines(containing: "trace-tests-after-remove").isEmpty)
    }

    @Test func nothingEnabledBuildsNoMessageOnAnyPath() {
        Trace.install(CapturingTracer(isEnabled: false))
        let attachment = Trace.add(ChannelTracer(isEnabled: false))
        defer { Trace.remove(attachment); Trace.install(StderrTracer()) }

        let evaluations = Mutex(0)
        func message() -> String {
            evaluations.withLock { $0 += 1 }
            return "trace-tests-nothing-enabled"
        }
        Trace.line(message())
        Trace.forward(message(), channel: .voiceDebug)

        #expect(Trace.isEnabled == false)
        #expect(Trace.isForwarding == false)
        #expect(evaluations.withLock { $0 } == 0)
    }

    @Test func forwardReachesAttachedTracersOnlyOnItsChannel() {
        let installed = CapturingTracer(isEnabled: true)
        Trace.install(installed)
        let attached = ChannelTracer(isEnabled: true)
        let attachment = Trace.add(attached)
        defer { Trace.remove(attachment); Trace.install(StderrTracer()) }

        #expect(Trace.isForwarding == true)
        Trace.forward("[canvas frame] +1 ms  trace-tests-frame\n", channel: .frame)
        Trace.forward("[canvas voice debug] +1 ms  trace-tests-debug\n", channel: .voiceDebug)

        // The installed sink already wrote these lines itself (stderr).
        #expect(installed.lines.filter { $0.contains("trace-tests-") && !$0.contains("[canvas] ") }.isEmpty)
        #expect(attached.channels(containing: "trace-tests-frame") == [.frame])
        #expect(attached.channels(containing: "trace-tests-debug") == [.voiceDebug])
    }

    @Test func speechTraceReachesAnAttachedTracerWithoutCanvasTrace() {
        let attached = ChannelTracer(isEnabled: true)
        let attachment = Trace.add(attached)
        defer { Trace.remove(attachment) }

        #expect(SpeechTrace.enabled == true)
        SpeechTrace.emit("trace-tests-speech")

        let lines = attached.lines(containing: "trace-tests-speech")
        #expect(lines.count == 1)
        #expect(lines.first?.hasPrefix("[canvas voice] ") == true)
        #expect(lines.first?.hasSuffix("ms trace-tests-speech\n") == true)
        #expect(attached.channels(containing: "trace-tests-speech") == [.voice])
    }
}
