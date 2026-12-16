import Foundation

public enum OTLPEncoder {

    /// Milliseconds, upper-inclusive.
    public static let bucketBounds: [Int] = [50, 100, 200, 300, 500, 750, 1000, 1500, 2000, 3000, 5000]

    static let scope: JSONValue = .object([("name", .string("saral.telemetry")), ("version", .string("1"))])

    // MARK: Traces

    /// The turn ends at its record's time; stages run back from there.
    public static func traces(_ records: [TelemetryRecord], resource: [TelemetryAttribute]) -> Data? {
        var spans: [JSONValue] = []
        for record in records {
            switch record.event {
            case let .turn(sample): spans += turnSpans(sample, endMs: milliseconds(record.time))
            case let .span(sample): spans.append(span(sample))
            default: continue
            }
        }
        guard !spans.isEmpty else { return nil }
        return JSONValue.object([("resourceSpans", .array([.object([
            ("resource", resourceJSON(resource)),
            ("scopeSpans", .array([.object([("scope", scope), ("spans", .array(spans))])])),
        ])]))]).data
    }

    static func turnSpans(_ sample: TurnSample, endMs: Int64) -> [JSONValue] {
        let ids = spanIds(sample, endMs: endMs)
        let stages: [(String, Int?)] = [
            ("voice.turn.stop_to_final", sample.stopToFinalMs),
            ("voice.turn.final_to_token", sample.finalToTokenMs),
            ("voice.turn.token_to_audio", sample.tokenToAudioMs),
        ]
        let known = stages.compactMap { $0.1 }.map { Int64(max(0, $0)) }
        let total = sample.stopToAudioMs.map { Int64(max(0, $0)) } ?? known.reduce(0, +)
        let stop = endMs - total
        let silence = Int64(max(0, sample.silenceMs ?? 0))

        // SERVER (2) so Grafana's span-metrics connector counts these turns.
        var spans = [span(trace: ids.trace, id: ids.root, parent: nil, name: "voice.turn",
                          start: stop - silence, end: endMs, attributes: turnAttributes(sample), kind: 2)]
        func child(_ name: String, _ start: Int64, _ end: Int64) {
            spans.append(span(trace: ids.trace, id: spanId(ids.trace, name), parent: ids.root,
                              name: name, start: start, end: end, attributes: []))
        }
        if sample.silenceMs != nil { child("voice.turn.silence", stop - silence, stop) }
        var cursor = stop
        for (name, value) in stages {
            guard let value else { continue }
            let length = Int64(max(0, value))
            child(name, cursor, cursor + length)
            cursor += length
        }
        if let barge = sample.bargeInStopMs {
            child("voice.turn.barge_in_stop", endMs - Int64(max(0, barge)), endMs)
        }
        return spans
    }

    static func span(_ sample: SpanSample) -> JSONValue {
        let start = milliseconds(sample.start)
        let base = span(trace: sample.traceId, id: sample.spanId, parent: sample.parentId, name: sample.name,
                        start: start, end: max(start, milliseconds(sample.end)), attributes: sample.attributes,
                        kind: sample.parentId == nil ? 2 : 1)
        guard case var .object(fields) = base else { return base }
        if !sample.events.isEmpty {
            fields.append(("events", .array(sample.events.map { event in
                var item: [(String, JSONValue)] = [("timeUnixNano", nanos(milliseconds(event.time))),
                                                   ("name", .string(event.name))]
                if !event.attributes.isEmpty { item.append(("attributes", attributesJSON(event.attributes))) }
                return .object(item)
            })))
        }
        if !sample.links.isEmpty {
            fields.append(("links", .array(sample.links.map { link in
                var item: [(String, JSONValue)] = [("traceId", .string(link.traceId)), ("spanId", .string(link.spanId))]
                if !link.attributes.isEmpty { item.append(("attributes", attributesJSON(link.attributes))) }
                return .object(item)
            })))
        }
        if let error = sample.error {
            fields.append(("status", .object([("code", .int(2)), ("message", .string(String(error.prefix(500))))])))
        }
        return .object(fields)
    }

    static func span(trace: String, id: String, parent: String?, name: String,
                     start: Int64, end: Int64, attributes: [TelemetryAttribute], kind: Int = 1) -> JSONValue {
        var fields: [(String, JSONValue)] = [("traceId", .string(trace)), ("spanId", .string(id))]
        if let parent { fields.append(("parentSpanId", .string(parent))) }
        fields += [
            ("name", .string(name)),
            ("kind", .int(kind)),
            ("startTimeUnixNano", nanos(start)),
            ("endTimeUnixNano", nanos(end)),
        ]
        if !attributes.isEmpty { fields.append(("attributes", attributesJSON(attributes))) }
        return .object(fields)
    }

    static func spanIds(_ sample: TurnSample, endMs: Int64) -> (trace: String, root: String) {
        let trace = sample.turnId.map { $0.uuidString.replacingOccurrences(of: "-", with: "").lowercased() }
            ?? String(TelemetryIdentity.sha256Hex("saral-trace:\(endMs):\(sample)").prefix(32))
        return (trace, spanId(trace, "voice.turn"))
    }

    static func spanId(_ trace: String, _ name: String) -> String {
        String(TelemetryIdentity.sha256Hex(trace + ":" + name).prefix(16))
    }

    static func turnAttributes(_ sample: TurnSample) -> [TelemetryAttribute] {
        var list = [TelemetryAttribute("turn.end", .string(sample.end.rawValue))]
        let timings: [(String, Int?)] = [
            ("turn.silence_ms", sample.silenceMs),
            ("turn.stop_to_final_ms", sample.stopToFinalMs),
            ("turn.final_to_token_ms", sample.finalToTokenMs),
            ("turn.token_to_audio_ms", sample.tokenToAudioMs),
            ("turn.stop_to_audio_ms", sample.stopToAudioMs),
            ("turn.barge_in_stop_ms", sample.bargeInStopMs),
        ]
        for case let (key, value?) in timings { list.append(TelemetryAttribute(key, .int(value))) }
        if let board = sample.boardId { list.append(TelemetryAttribute("board.id", .string(board.uuidString.lowercased()))) }
        if let repo = sample.repoHash { list.append(TelemetryAttribute("repo.hash", .string(repo))) }
        return list + sample.extra
    }

    // MARK: Metrics

    /// Cumulative because Prometheus (and Mimir) drop delta points.
    public static func metrics(_ totals: MetricTotals, resource: [TelemetryAttribute],
                               start: Date, end: Date) -> Data? {
        let window: [(String, JSONValue)] = [
            ("startTimeUnixNano", nanos(milliseconds(start))),
            ("timeUnixNano", nanos(milliseconds(end))),
        ]
        var metrics: [JSONValue] = []
        for (name, _) in MetricTotals.stages {
            guard let histogram = totals.histograms[name] else { continue }
            metrics.append(.object([
                ("name", .string(name)),
                ("unit", .string("ms")),
                ("histogram", .object([
                    ("aggregationTemporality", .int(2)),
                    ("dataPoints", .array([histogramPoint(histogram, window: window)])),
                ])),
            ]))
        }
        let byEnd = TurnEnd.allCases.compactMap { end in totals.turns[end.rawValue].map { (end.rawValue, $0) } }
        if let counter = counter("turn.count", key: "end", counts: byEnd, window: window) { metrics.append(counter) }
        let byKind = ErrorKind.allCases.compactMap { kind in totals.errors[kind.rawValue].map { (kind.rawValue, $0) } }
        if let counter = counter("error.count", key: "kind", counts: byKind, window: window) { metrics.append(counter) }
        guard !metrics.isEmpty else { return nil }
        return JSONValue.object([("resourceMetrics", .array([.object([
            ("resource", resourceJSON(resource)),
            ("scopeMetrics", .array([.object([("scope", scope), ("metrics", .array(metrics))])])),
        ])]))]).data
    }

    public static func metrics(_ records: [TelemetryRecord], resource: [TelemetryAttribute],
                               start: Date, end: Date) -> Data? {
        var totals = MetricTotals()
        totals.add(records)
        return metrics(totals, resource: resource, start: start, end: end)
    }

    static func histogramPoint(_ histogram: MetricTotals.Histogram, window: [(String, JSONValue)]) -> JSONValue {
        var fields = window + [
            ("count", .string(String(histogram.count))),
            ("sum", .double(Double(histogram.sum))),
            ("bucketCounts", .array(histogram.buckets.map { .string(String($0)) })),
            ("explicitBounds", .array(bucketBounds.map { .double(Double($0)) })),
        ]
        if histogram.count > 0 {
            fields += [("min", .double(Double(histogram.min))), ("max", .double(Double(histogram.max)))]
        }
        return .object(fields)
    }

    static func counter(_ name: String, key: String, counts: [(String, Int)],
                        window: [(String, JSONValue)]) -> JSONValue? {
        let points: [JSONValue] = counts.map { value, count in
            .object(window + [
                ("asInt", .string(String(count))),
                ("attributes", attributesJSON([TelemetryAttribute(key, .string(value))])),
            ])
        }
        guard !points.isEmpty else { return nil }
        return .object([
            ("name", .string(name)),
            ("unit", .string("1")),
            ("sum", .object([
                ("aggregationTemporality", .int(2)),
                ("isMonotonic", .bool(true)),
                ("dataPoints", .array(points)),
            ])),
        ])
    }

    // MARK: Logs

    public static func logs(_ records: [TelemetryRecord], resource: [TelemetryAttribute]) -> Data? {
        guard !records.isEmpty else { return nil }
        let logRecords: [JSONValue] = records.map(logRecord)
        return JSONValue.object([("resourceLogs", .array([.object([
            ("resource", resourceJSON(resource)),
            ("scopeLogs", .array([.object([("scope", scope), ("logRecords", .array(logRecords))])])),
        ])]))]).data
    }

    static func logRecord(_ record: TelemetryRecord) -> JSONValue {
        let ms = milliseconds(record.time)
        var severity = (9, "INFO")
        var attributes: [TelemetryAttribute] = []
        var link: (trace: String, root: String)?
        switch record.event {
        case let .turn(sample):
            attributes = turnAttributes(sample)
            link = spanIds(sample, endMs: ms)
        case let .span(sample):
            attributes = sample.attributes
            link = (sample.traceId, sample.spanId)
        case .conversationStarted:
            break
        case let .conversationEnded(turns):
            attributes = [TelemetryAttribute("conversation.turns", .int(turns))]
        case let .error(kind, code):
            severity = (17, "ERROR")
            attributes = [TelemetryAttribute("error.kind", .string(kind.rawValue)),
                          TelemetryAttribute("error.code", .string(code.rawValue))]
        case let .modelLoaded(model, loadMs):
            attributes = [TelemetryAttribute("model", .string(model.rawValue)),
                          TelemetryAttribute("model.load_ms", .int(loadMs))]
        case let .fallback(model, from, to):
            severity = (13, "WARN")
            attributes = [TelemetryAttribute("model", .string(model.rawValue)),
                          TelemetryAttribute("fallback.from", .string(from.rawValue)),
                          TelemetryAttribute("fallback.to", .string(to.rawValue))]
        case let .memoryHigh(thresholdMB, footprintMB, growth):
            severity = (13, "WARN")
            attributes = [TelemetryAttribute("memory.threshold_mb", .int(thresholdMB)),
                          TelemetryAttribute("memory.footprint_mb", .int(footprintMB))]
            if let growth { attributes.append(TelemetryAttribute("memory.growth_mb_per_min", .int(growth))) }
        }
        var fields: [(String, JSONValue)] = [
            ("timeUnixNano", nanos(ms)),
            ("observedTimeUnixNano", nanos(ms)),
            ("severityNumber", .int(severity.0)),
            ("severityText", .string(severity.1)),
            ("body", .object([("stringValue", .string(record.event.name))])),
        ]
        if !attributes.isEmpty { fields.append(("attributes", attributesJSON(attributes))) }
        if let link { fields += [("traceId", .string(link.trace)), ("spanId", .string(link.root))] }
        return .object(fields)
    }

    // MARK: Shared

    static func resourceJSON(_ attributes: [TelemetryAttribute]) -> JSONValue {
        .object([("attributes", attributesJSON(attributes))])
    }

    static func attributesJSON(_ attributes: [TelemetryAttribute]) -> JSONValue {
        .array(attributes.map { attribute in
            let value: (String, JSONValue) = switch attribute.value {
            case let .string(text): ("stringValue", .string(text))
            case let .int(number): ("intValue", .string(String(number)))
            case let .bool(flag): ("boolValue", .bool(flag))
            case let .double(number): ("doubleValue", .double(number))
            }
            return .object([("key", .string(attribute.key)), ("value", .object([value]))])
        })
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    static func nanos(_ milliseconds: Int64) -> JSONValue {
        .string(String(milliseconds * 1_000_000))
    }
}

public struct MetricTotals: Sendable, Equatable {
    public struct Histogram: Sendable, Equatable {
        var count = 0
        var sum = 0
        var buckets = [Int](repeating: 0, count: OTLPEncoder.bucketBounds.count + 1)
        var min = Int.max
        var max = Int.min

        mutating func add(_ value: Int) {
            count += 1
            sum += value
            buckets[OTLPEncoder.bucketBounds.firstIndex { value <= $0 } ?? OTLPEncoder.bucketBounds.count] += 1
            min = Swift.min(min, value)
            max = Swift.max(max, value)
        }
    }

    static var stages: [(String, KeyPath<TurnSample, Int?>)] { [
        ("turn.stop_to_final", \.stopToFinalMs),
        ("turn.final_to_token", \.finalToTokenMs),
        ("turn.token_to_audio", \.tokenToAudioMs),
        ("turn.stop_to_audio", \.stopToAudioMs),
        ("turn.barge_in_stop", \.bargeInStopMs),
    ] }

    var histograms: [String: Histogram] = [:]
    var turns: [String: Int] = [:]
    var errors: [String: Int] = [:]

    public init() {}

    /// Posted just before `next` so `rate()` sees each new series rise from zero.
    public func startingAtZero(_ next: MetricTotals) -> MetricTotals? {
        var zeros = self
        for name in next.histograms.keys where zeros.histograms[name] == nil { zeros.histograms[name] = Histogram() }
        for end in next.turns.keys where zeros.turns[end] == nil { zeros.turns[end] = 0 }
        for kind in next.errors.keys where zeros.errors[kind] == nil { zeros.errors[kind] = 0 }
        return zeros == self ? nil : zeros
    }

    @discardableResult
    public mutating func add(_ records: [TelemetryRecord]) -> Bool {
        var changed = false
        for record in records {
            switch record.event {
            case let .turn(sample):
                for (name, path) in Self.stages {
                    if let value = sample[keyPath: path] { histograms[name, default: Histogram()].add(value) }
                }
                turns[sample.end.rawValue, default: 0] += 1
                changed = true
            case let .error(kind, _):
                errors[kind.rawValue, default: 0] += 1
                changed = true
            default:
                break
            }
        }
        return changed
    }
}
