import Base
import Foundation
import Runtime
import Synchronization
import TelemetryKit

// One trace per tour; its id lives in the checkpoint so a resume continues it. Same switch as turn traces.
// No words: a fixed tour line's text is attached only when "Share prompts and replies" is on.

/// Posted from any thread; a no-op while no tour listens.
enum GuideTourTap {
    typealias Listener = @Sendable (String, [String: ProductEventValue]) -> Void

    private static let listener = Mutex<Listener?>(nil)

    static func listen(_ body: Listener?) {
        listener.withLock { $0 = body }
    }

    static func post(_ name: String, _ attributes: [String: ProductEventValue]) {
        guard let body = listener.withLock({ $0 }) else { return }
        body(name, attributes)
    }
}

@MainActor
final class GuideTourTrace {

    struct Saved: Codable, Equatable {
        var traceID: String
        var startedAt: Date
        /// 1 on the launch that started the tour, then one more per resume.
        var run: Int
    }

    static let version = 2
    static let rootName = "guide_tour"

    let traceID: String
    let startedAt: Date
    let run: Int
    private let runStart = Date()
    private let firstRootID: String
    private let runRootID: String
    private var rootAttributes: [String: ProductEventValue]
    private var rootEvents: [SpanEventSample] = []
    private var finished = false
    private var firstStopOfResume: Bool

    private struct OpenSpan {
        let name: String
        let stop: String
        let id: String
        let start: Date
        var attributes: [String: ProductEventValue] = [:]
        var events: [SpanEventSample] = []
        var links: [SpanLinkSample] = []
    }

    private var stop: OpenSpan?
    /// When the next change is not a plain advance (a skip, a decline).
    var pendingOutcome: String?
    private(set) var lastStop = "none"

    var saved: Saved { Saved(traceID: traceID, startedAt: startedAt, run: run) }
    var msSinceStart: Int { Int(Date().timeIntervalSince(startedAt) * 1000) }

    init(continuing saved: Saved?, boardID: UUID, agents: [GuideTour.Agent], resumedFrom: String?) {
        let trace = saved?.traceID ?? TurnTracingRandom.hex(16)
        traceID = trace
        startedAt = saved?.startedAt ?? Date()
        run = (saved?.run ?? 0) + 1
        firstRootID = TurnTracing.spanId(trace, Self.rootName)
        runRootID = run == 1 ? firstRootID : TurnTracing.spanId(trace, "\(Self.rootName).run\(run)")
        firstStopOfResume = saved != nil
        let signedIn = agents.filter(\.signedIn).map(\.id.rawValue)
        rootAttributes = [
            "guide_tour.version": .int(Self.version),
            "guide_tour.run": .int(run),
            "guide_tour.agents_signed_in": .string(signedIn.joined(separator: ",")),
            "guide_tour.agents_found": .int(agents.count),
            "board.id": .string(boardID.uuidString.lowercased()),
            "app.version": .string(CanvasVersion.current),
            "posthogDistinctId": .string(ProductAnalytics.shared.distinctId),
        ]
        if let resumedFrom { rootAttributes["guide_tour.resumed_from"] = .string(resumedFrom) }
        if saved == nil {
            ProductAnalytics.shared.guideTourStarted(traceID: trace, version: Self.version, agentsSignedIn: signedIn)
        }
        Trace.line("guide tour v2 trace=\(trace) run=\(run)")
    }

    // MARK: - Stops

    func enter(_ name: String, outcome: String? = nil) {
        guard !finished, stop?.stop != name else { return }
        closeStop(outcome: outcome ?? pendingOutcome ?? "advanced")
        pendingOutcome = nil
        stop = OpenSpan(name: "\(Self.rootName).stop.\(name)", stop: name, id: TurnTracingRandom.hex(8), start: Date())
        lastStop = name
        ProductAnalytics.shared.guideTourStopEntered(traceID: traceID, stop: name, msSinceStart: msSinceStart,
                                                     resumed: firstStopOfResume)
        firstStopOfResume = false
    }

    private func closeStop(outcome: String) {
        guard var open = stop else { return }
        stop = nil
        let end = Date()
        open.attributes["guide_tour.stop"] = .string(open.stop)
        open.attributes["guide_tour.outcome"] = .string(outcome)
        open.attributes["guide_tour.duration_ms"] = .int(Int(end.timeIntervalSince(open.start) * 1000))
        send(name: open.name, id: open.id, parent: runRootID, start: open.start, end: end,
             attributes: open.attributes, events: open.events, links: open.links)
    }

    /// The last value wins.
    func set(_ key: String, _ value: ProductEventValue) {
        stop?.attributes[key] = value
    }

    /// On the run's root between stops.
    func event(_ name: String, _ attributes: [String: ProductEventValue] = [:]) {
        guard !finished else { return }
        let sample = SpanEventSample(name: name, time: Date(), attributes: Telemetry.attributes(attributes))
        if stop != nil { stop?.events.append(sample) } else { rootEvents.append(sample) }
    }

    @discardableResult
    func child(_ name: String, start: Date, end: Date = Date(), attributes: [String: ProductEventValue],
               links: [SpanLinkSample] = [], error: String? = nil, parent: String? = nil) -> String {
        let id = TurnTracingRandom.hex(8)
        send(name: "\(Self.rootName).\(name)", id: id, parent: parent ?? stop?.id ?? runRootID, start: start, end: end,
             attributes: attributes, events: [], links: links, error: error)
        return id
    }

    var stopSpanID: String? { stop?.id }

    // MARK: - End

    /// `completed`, or `quit` (a resume may follow).
    func end(outcome: String, attributes: [String: ProductEventValue] = [:]) {
        guard !finished else { return }
        closeStop(outcome: outcome)
        finished = true
        var root = rootAttributes
        root.merge(attributes) { _, new in new }
        root["guide_tour.outcome"] = .string(outcome)
        root["guide_tour.last_stop"] = .string(lastStop)
        root["guide_tour.ms_since_tour_start"] = .int(msSinceStart)
        send(name: run == 1 ? Self.rootName : "\(Self.rootName).resumed", id: runRootID,
             parent: run == 1 ? nil : firstRootID, start: run == 1 ? startedAt : runStart, end: Date(),
             attributes: root, events: rootEvents, links: [])
    }

    static func dropped(_ saved: Saved, lastStop: String, reason: String) {
        let ms = Int(Date().timeIntervalSince(saved.startedAt) * 1000)
        let now = Date()
        send(SpanSample(traceId: saved.traceID, spanId: TurnTracingRandom.hex(8),
                        parentId: TurnTracing.spanId(saved.traceID, rootName), name: "\(rootName).ended",
                        start: now, end: now,
                        attributes: Telemetry.attributes(["guide_tour.outcome": .string(reason),
                                                          "guide_tour.last_stop": .string(lastStop),
                                                          "guide_tour.ms_since_tour_start": .int(ms)])))
        ProductAnalytics.shared.guideTourAbandoned(traceID: saved.traceID, lastStop: lastStop, reason: reason,
                                                   msSinceStart: ms)
    }

    // MARK: - Sending

    private func send(name: String, id: String, parent: String?, start: Date, end: Date,
                      attributes: [String: ProductEventValue], events: [SpanEventSample],
                      links: [SpanLinkSample], error: String? = nil) {
        Self.send(SpanSample(traceId: traceID, spanId: id, parentId: parent, name: name, start: start,
                             end: max(start, end), attributes: Telemetry.attributes(attributes), error: error,
                             events: events, links: links))
    }

    /// Fire and forget, off the main actor, only with analytics on.
    private static func send(_ sample: SpanSample) {
        guard TurnTracing.analyticsOn else { return }
        DispatchQueue.global(qos: .utility).async { Telemetry.shared.record(.span(sample)) }
    }

    static func link(toTurn operationID: UUID) -> SpanLinkSample {
        SpanLinkSample(traceId: TurnTracing.traceId(operationID), spanId: TurnTracing.rootSpanId(operationID),
                       attributes: [TelemetryAttribute("link.kind", .string("voice_turn"))])
    }
}

/// Fed from any thread.
final class GuideTourLineMeter: Sendable {
    struct Reading: Sendable {
        var reports = 0
        var cutReports = 0
        var framesPlayed = 0
        var framesGenerated = 0
        var estimated = false
        var callbackFirst: [String: ProductEventValue]?
        var callStopped = false
        var engineReplaced = false
    }

    private let state = Mutex<Reading?>(nil)
    /// Lines between `begin()` and `finish()`. The playback observer is installed only while this is above zero, so it never sees lines that are not the tour's.
    private let active = Mutex(0)
    let owner: String

    init(owner: String) {
        self.owner = owner
    }

    func begin() {
        active.withLock { count in
            if count == 0 { SpeechTrace.observePlayback { [self] playback in played(playback) } }
            count += 1
        }
        state.withLock { $0 = Reading() }
    }

    func finish() -> Reading {
        let reading = state.withLock { current in defer { current = nil }; return current ?? Reading() }
        active.withLock { count in
            count = max(0, count - 1)
            if count == 0 { SpeechTrace.observePlayback(nil) }
        }
        return reading
    }

    func played(_ playback: UtterancePlayback) {
        guard playback.owner == owner else { return }
        state.withLock { reading in
            reading?.reports += 1
            if playback.outcome == .cut { reading?.cutReports += 1 }
            reading?.framesPlayed += playback.framesPlayed
            reading?.framesGenerated += playback.framesGenerated
            if playback.isEstimated { reading?.estimated = true }
        }
    }

    func tapped(_ name: String, _ attributes: [String: ProductEventValue]) {
        state.withLock { reading in
            guard reading != nil else { return }
            switch name {
            case "player_callback_first": if reading?.callbackFirst == nil { reading?.callbackFirst = attributes }
            case "call_stop": reading?.callStopped = true
            case "engine_replaced": reading?.engineReplaced = true
            default: break
            }
        }
    }
}
