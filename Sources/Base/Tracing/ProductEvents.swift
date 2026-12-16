import Synchronization

/// Counts, flags and short labels only: never board content, paths, transcripts or names.
public enum ProductEventValue: Sendable, Equatable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case strings([String])
    /// Sent as structured JSON (`$ai_input`, `$ai_output_choices`).
    case json(String)
}

/// The app installs the PostHog sink (`ProductAnalytics`); lower layers never see PostHog.
public protocol ProductEventSink: Sendable {
    func capture(_ event: String, properties: [String: ProductEventValue])
}

/// Events before a sink is installed are buffered, oldest dropped past `bufferLimit`. The sink decides whether to send.
public enum ProductEvents {
    static let bufferLimit = 100
    private struct State {
        var sink: (any ProductEventSink)?
        var pending: [(String, [String: ProductEventValue])] = []
    }
    private static let state = Mutex(State())

    public static func install(_ newSink: any ProductEventSink) {
        let waiting = state.withLock { s -> [(String, [String: ProductEventValue])] in
            s.sink = newSink
            defer { s.pending = [] }
            return s.pending
        }
        for (event, properties) in waiting { newSink.capture(event, properties: properties) }
    }

    /// Fire and forget.
    public static func capture(_ event: String, _ properties: [String: ProductEventValue] = [:]) {
        let current = state.withLock { s -> (any ProductEventSink)? in
            if s.sink == nil {
                s.pending.append((event, properties))
                if s.pending.count > bufferLimit { s.pending.removeFirst() }
            }
            return s.sink
        }
        current?.capture(event, properties: properties)
    }
}
