import Synchronization

/// Stderr tells channels apart by prefix; an attached tracer gets it as a field.
public enum TraceChannel: String, Sendable, CaseIterable {
    /// `Trace.line`: `[canvas] …`.
    case canvas
    /// `SpeechTrace.emit`: `[canvas voice] …`.
    case voice
    /// `VoiceDebugObserver`'s event log: `[canvas voice debug] …`.
    case voiceDebug
    /// `VoiceDebugObserver`'s per-frame lines: `[canvas frame] …`.
    case frame
    /// BicycleState's change stream: `[canvas state] store seq=…`.
    case state
}

/// `Base` declares the port; the process installs a sink (`Runtime.StderrTracer`).
public protocol Tracer: Sendable {
    /// Read before a message is built, so a disabled tracer costs one check.
    var isEnabled: Bool { get }
    /// One complete line, newline included.
    func write(_ line: String)
    /// Defaults to `write(_:)`.
    func write(_ line: String, channel: TraceChannel)
}

extension Tracer {
    public func write(_ line: String, channel: TraceChannel) { write(line) }
}

public struct TraceAttachment: Hashable, Sendable {
    fileprivate let id: UInt64
}

/// The process-wide trace. Lines read `[canvas] <message>\n`; `scripts/turn-timing.py` parses that format.
/// Attached tracers also receive lines other traces wrote to stderr themselves (`forward`).
public enum Trace {
    private struct Sinks {
        var installed: (any Tracer)?
        var attached: [(attachment: TraceAttachment, tracer: any Tracer)] = []
        var nextID: UInt64 = 0
    }

    private static let sinks = Mutex(Sinks())
    /// Read without the lock so the voice path's per-chunk check stays one atomic load.
    private static let attachedCount = Atomic<Int>(0)

    /// Before install, lines are dropped.
    public static func install(_ tracer: any Tracer) {
        sinks.withLock { $0.installed = tracer }
    }

    @discardableResult
    public static func add(_ tracer: any Tracer) -> TraceAttachment {
        sinks.withLock {
            let attachment = TraceAttachment(id: $0.nextID)
            $0.nextID += 1
            $0.attached.append((attachment, tracer))
            attachedCount.store($0.attached.count, ordering: .releasing)
            return attachment
        }
    }

    /// A second call does nothing.
    public static func remove(_ attachment: TraceAttachment) {
        sinks.withLock {
            $0.attached.removeAll { $0.attachment == attachment }
            attachedCount.store($0.attached.count, ordering: .releasing)
        }
    }

    public static var isEnabled: Bool {
        !enabledTracers(includingInstalled: true).isEmpty
    }

    /// For traces that write stderr themselves and `forward` a copy.
    public static var isForwarding: Bool {
        attachedCount.load(ordering: .acquiring) > 0 && !enabledTracers(includingInstalled: false).isEmpty
    }

    public static func line(_ message: @autoclosure () -> String, channel: TraceChannel = .canvas) {
        let tracers = enabledTracers(includingInstalled: true)
        guard !tracers.isEmpty else { return }
        let line = "[canvas] \(message())\n"
        for tracer in tracers { tracer.write(line, channel: channel) }
    }

    /// A line its trace already wrote to stderr. Never reaches the installed sink.
    public static func forward(_ line: @autoclosure () -> String, channel: TraceChannel) {
        guard attachedCount.load(ordering: .acquiring) > 0 else { return }
        let tracers = enabledTracers(includingInstalled: false)
        guard !tracers.isEmpty else { return }
        let text = line()
        for tracer in tracers { tracer.write(text, channel: channel) }
    }

    /// Read under the lock, written outside it.
    private static func enabledTracers(includingInstalled: Bool) -> [any Tracer] {
        let (installed, attached) = sinks.withLock { ($0.installed, $0.attached.map(\.tracer)) }
        var tracers: [any Tracer] = []
        if includingInstalled, let installed, installed.isEnabled { tracers.append(installed) }
        for tracer in attached where tracer.isEnabled { tracers.append(tracer) }
        return tracers
    }
}
