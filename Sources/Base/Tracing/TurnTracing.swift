import Crypto
import Foundation
import Synchronization

/// Handed to the installed sink (the app's OTLP exporter).
public struct TurnSpan: Sendable {
    public var traceId: String
    public var spanId: String
    public var parentId: String?
    public var name: String
    public var start: Date
    public var end: Date
    public var attributes: [String: ProductEventValue]
    /// Set when the step failed; the span's status is an error.
    public var error: String?
}

/// One trace per turn; the trace id is the operation id as 32 hex, so timing, decision and cloud spans share a tree.
/// Nothing is recorded when analytics are off; words only when `sharesText`.
public enum TurnTracing {

    public struct Settings: Sendable {
        public var analytics: @Sendable () -> Bool
        public var shareText: @Sendable () -> Bool
        public var distinctId: @Sendable () -> String?

        public init(analytics: @escaping @Sendable () -> Bool,
                    shareText: @escaping @Sendable () -> Bool,
                    distinctId: @escaping @Sendable () -> String?) {
            self.analytics = analytics
            self.shareText = shareText
            self.distinctId = distinctId
        }
    }

    public struct Context: Sendable, Equatable {
        public let traceId: String
        public let spanId: String

        public init(traceId: String, spanId: String) {
            self.traceId = traceId
            self.spanId = spanId
        }
    }

    private struct Turn {
        var began: Date
        var input: String
        var rootEmitted = false
        var lastEnd: Date
        var failed = false
        var attributes: [String: ProductEventValue] = [:]
    }

    private struct State {
        var settings: Settings?
        var sink: (@Sendable (TurnSpan) -> Void)?
        var turns: [UUID: Turn] = [:]
        var order: [UUID] = []
        var current: UUID?
        var runs: [UUID: UUID] = [:]
    }

    private static let state = Mutex(State())

    /// A root no timing line sent (a typed turn) is sent this long after it began.
    static let finishAfter: TimeInterval = 120
    /// A request this long after the turn began is not part of it.
    static let currentWindow: TimeInterval = 90
    static let kept = 32

    /// Set with `$active.withValue(...)`; `traceparent` prefers it to the turn root.
    @TaskLocal public static var active: Context?

    public static func install(_ settings: Settings, sink: @escaping @Sendable (TurnSpan) -> Void) {
        state.withLock {
            $0.settings = settings
            $0.sink = sink
        }
    }

    // MARK: Switches

    /// Release builds only, so dev traffic never reaches prod. `POSTHOG_ENABLED=1`/`0` overrides.
    public static let postHogAllowed: Bool = {
        let flag = ProcessInfo.processInfo.environment["POSTHOG_ENABLED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if flag == "0" { return false }
        #if DEBUG
        return flag == "1"
        #else
        return true
        #endif
    }()

    /// Off: nothing is recorded and Bicycle Cloud is told to send nothing.
    public static var analyticsOn: Bool {
        guard let settings = state.withLock({ $0.settings }) else { return false }
        return settings.analytics()
    }

    /// Analytics on and "Share prompts and replies" on.
    public static var sharesText: Bool {
        guard let settings = state.withLock({ $0.settings }) else { return false }
        return settings.analytics() && settings.shareText()
    }

    // MARK: Ids

    public static func traceId(_ operationID: UUID) -> String {
        operationID.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// The same derivation `OTLPEncoder` uses.
    public static func spanId(_ traceId: String, _ key: String) -> String {
        SHA256.hash(data: Data((traceId + ":" + key).utf8)).prefix(8)
            .map { String(format: "%02x", $0) }.joined()
    }

    public static func rootSpanId(_ operationID: UUID) -> String {
        spanId(traceId(operationID), "voice.turn")
    }

    public static func context(_ operationID: UUID, key: String) -> Context {
        Context(traceId: traceId(operationID), spanId: spanId(traceId(operationID), key))
    }

    static func randomHex(_ bytes: Int) -> String {
        (0..<bytes).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: Turns

    /// `text` is kept on the root only when words may be shared.
    public static func begin(_ operationID: UUID, input: String, text: String?) {
        let now = Date()
        state.withLock { state in
            if state.turns[operationID] == nil {
                state.turns[operationID] = Turn(began: now, input: input, lastEnd: now)
                state.order.append(operationID)
                while state.order.count > kept {
                    state.turns[state.order.removeFirst()] = nil
                }
            }
            state.current = operationID
        }
        if let text, sharesText { note(operationID, ["canvas.transcript": .string(text)]) }
        afterDelay(finishAfter) { finish(operationID) }
    }

    public static var current: UUID? {
        state.withLock { state in
            guard let id = state.current, let turn = state.turns[id],
                  Date().timeIntervalSince(turn.began) <= currentWindow else { return nil }
            return id
        }
    }

    public static var currentTraceId: String? { current.map(traceId) }

    public static func note(_ operationID: UUID, _ attributes: [String: ProductEventValue]) {
        state.withLock { state in
            state.turns[operationID]?.attributes.merge(attributes) { _, new in new }
        }
    }

    /// Without sending it. The guide tour copies its `guide.*` keys from here.
    public static func noted(_ operationID: UUID) -> [String: ProductEventValue] {
        state.withLock { $0.turns[operationID]?.attributes ?? [:] }
    }

    /// The timing line sends the root; it is not sent again.
    public static func takeRoot(_ operationID: UUID) -> (input: String?, attributes: [String: ProductEventValue]) {
        state.withLock { state in
            state.turns[operationID]?.rootEmitted = true
            let turn = state.turns[operationID]
            return (turn?.input, turn?.attributes ?? [:])
        }
    }

    /// For a turn no timing line sent (typed or click).
    public static func finish(_ operationID: UUID) {
        let pending: (Turn, Settings?)? = state.withLock { state in
            guard let turn = state.turns[operationID], !turn.rootEmitted else { return nil }
            state.turns[operationID]?.rootEmitted = true
            return (turn, state.settings)
        }
        guard let (turn, _) = pending else { return }
        var attributes = turn.attributes
        attributes["turn.input"] = .string(turn.input)
        attributes["turn.end"] = .string("no_timing")
        emit(TurnSpan(traceId: traceId(operationID), spanId: rootSpanId(operationID), parentId: nil,
                      name: "voice.turn", start: turn.began, end: max(turn.lastEnd, turn.began),
                      attributes: attributes, error: turn.failed ? "a step failed" : nil))
    }

    /// At quit.
    public static func finishAll() {
        let ids = state.withLock { $0.order }
        for id in ids { finish(id) }
    }

    // MARK: Background runs

    public static func bindRun(_ runID: UUID) {
        state.withLock { state in
            if let current = state.current { state.runs[runID] = current }
        }
    }

    public static func turn(ofRun runID: UUID) -> UUID? {
        state.withLock { $0.runs[runID] }
    }

    // MARK: Spans

    /// `key` makes the span id (default `name`); requests inside it use `context(operationID, key:)`.
    @discardableResult
    public static func record(_ operationID: UUID?, _ name: String, key: String? = nil,
                              start: Date, end: Date = Date(),
                              attributes: [String: ProductEventValue] = [:],
                              error: String? = nil) -> String? {
        guard let operationID, analyticsOn else { return nil }
        let trace = traceId(operationID)
        let id = spanId(trace, key ?? name)
        state.withLock { state in
            if var turn = state.turns[operationID] {
                turn.lastEnd = max(turn.lastEnd, end)
                if error != nil { turn.failed = true }
                state.turns[operationID] = turn
            }
        }
        emit(TurnSpan(traceId: trace, spanId: id, parentId: rootSpanId(operationID), name: name,
                      start: start, end: max(end, start), attributes: attributes, error: error))
        return id
    }

    private static func emit(_ span: TurnSpan) {
        guard analyticsOn, let sink = state.withLock({ $0.sink }) else { return }
        sink(span)
    }

    // MARK: Request headers

    /// The active span, else the turn root, else a short root of its own (`saral.request` unless `record` is false).
    public static func traceparent(path: String, record: Bool = true) -> String {
        let context: Context
        if let active {
            context = active
        } else if let current {
            context = Context(traceId: traceId(current), spanId: rootSpanId(current))
        } else {
            context = Context(traceId: randomHex(16), spanId: randomHex(8))
            if record, analyticsOn {
                let now = Date()
                emit(TurnSpan(traceId: context.traceId, spanId: context.spanId, parentId: nil,
                              name: "saral.request", start: now, end: now,
                              attributes: ["http.route": .string(path)], error: nil))
            }
        }
        return "00-\(context.traceId)-\(context.spanId)-01"
    }

    public static func headers(path: String) -> [String: String] {
        // Grafana still gets debug spans through the relay; only PostHog is withheld.
        let analytics = analyticsOn && postHogAllowed
        var headers = [
            // Relay POSTs get a fresh unrecorded trace so they do not land inside a turn.
            "traceparent": path.contains("/otlp/")
                ? "00-\(randomHex(16))-\(randomHex(8))-01" : traceparent(path: path),
            "x-bicycle-analytics": analytics ? "on" : "off",
            "x-bicycle-trace-text": sharesText ? "on" : "off",
        ]
        if analytics, let id = state.withLock({ $0.settings })?.distinctId(), !id.isEmpty {
            headers["x-bicycle-distinct-id"] = id
        }
        return headers
    }
}

/// Random hex ids for spans and traces that belong to no turn.
public enum TurnTracingRandom {
    public static func hex(_ bytes: Int) -> String { TurnTracing.randomHex(bytes) }
}
